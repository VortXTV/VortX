import { Storage } from "./auth-adoption.fixtures.mjs";
import { test, mock } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// The web next episode: its sources are found ahead of time when the player asks (never opening a link), used at
// once when the viewer moves on, and its automatic pick follows the source being watched. Real detail rendering,
// ranking and actions; only transport, storage and the video sink are fixtures.
const mocks = {
  "../lib/addon": `export const fetchMeta=(a,t,id)=>globalThis.detailFixture.meta(id);
    export const fetchStreams=(a,t,id,listing)=>globalThis.detailFixture.fetchStreams(id,listing,a);
    export const fetchSimilar=async(_item,_providers,request)=>{
      const f=globalThis.detailFixture;
      if (f.similar) request.admitted?.({ current:()=>globalThis.detailFixture===f && !f.similarExpired, aliases:id=>[id] });
      return f.similar??[];
    }; export const fetchSubtitles=async(...args)=>globalThis.detailFixture.subtitles?.(...args)??[];`,
  "../lib/player": `export const play=async(url,title,options)=>{const f=globalThis.detailFixture;f.beforePlay?.();f.token++;f.open=true;f.played.push({url,title,options});f.onPlay?.();};
    export const currentPlayToken=()=>globalThis.detailFixture.token; export const setSkipSegments=()=>{globalThis.detailFixture.skipDeliveries++;};
    export const close=()=>{const f=globalThis.detailFixture;f.token++;f.closed+=1;f.open=false;}; export const isPlayerOpen=()=>!!globalThis.detailFixture?.open;`,
  "../lib/desktop": `export const isDesktop=()=>false; export const nativePlaybackOwned=()=>false;`,
  "../lib/nativePlayer": `export const playNative=async()=>{}; export const releaseNative=()=>{};`,
  "../lib/store": `export const installedUrls=()=>globalThis.detailFixture?.installed ?? [];
    export const captureProgressAdmission=()=>{const scope=globalThis.detailFixture.account;return ()=>scope===globalThis.detailFixture.account};
    export const cwPosition=()=>0; export const completedMovieIds=()=>null; export const completedEpisodeIds=()=>new Set(globalThis.detailFixture?.finished); export const cwProgressForEpisodes=ids=>ids.map(()=>0); export const cwResumeId=()=>null;
    export const inLibrary=()=>false; export const toggleLibrary=()=>{};
    export const hasNativeAccountProjection=()=>false; export const canEditAccountWatchlist=()=>false;
    export const inAccountWatchlist=()=>false; export const setAccountWatchlist=()=>false;`,
  "../lib/sourcePreferences": "export const sourcePreferences=()=>globalThis.detailLocal??{}; export const captureSourceChecks=()=>()=>!globalThis.detailFixture.checksRetired;",
  "../lib/settings": `const base={useAddonOrder:true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en",preferredQuality:0};
    export const getSettings=()=>({...base,...(globalThis.detailSettings??{})});
    export const updateSettings=(patch)=>{globalThis.detailSettings={...(globalThis.detailSettings??{}),...patch};};`,
  "../lib/trailer": `export const resolveBackendTrailer=async()=>null; export const userTrailerLang=()=>"en";`,
  "../lib/skip": `export const fetchSkipSegments=async(...args)=>{
      const f=globalThis.detailFixture; f.skipRequests.push(args.slice(0,3)); return f.pendingTiming?.promise??[];
    };`,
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
// Real provider-order admission needs an empty browser tab, distinct from inaccessible storage.
globalThis.sessionStorage = new Storage();
globalThis.localStorage = new Storage();
// Preparing an episode must never open a link: no request leaves except the add-on stream listing (a fixture).
globalThis.fetch = async (url) => { throw new Error(`a request left the page: ${url}`); };
const { openDetail: openPage, closeDetail, handleDetailClick } = await import("../views/detail.ts");
let currentHost;
function openDetail(host, ...args) {
  currentHost = host;
  return openPage(host, ...args);
}
const { close: closePlayer } = await import(`data:text/javascript,${encodeURIComponent(mocks["../lib/player"])}`);
const flush = () => new Promise((resolve) => setImmediate(resolve));
/** Press a control with `data`, as a click on it would (the page resolves rows by their data, as it drew them). */
function action(name, data = {}) {
  if (name === "play-best") return handleDetailClick(currentHost.querySelector('[data-action="play-best"]'));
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
const row = (id, name, extra = {}) => ({ url: `https://media.invalid/${id}/${encodeURIComponent(name)}`, name, description: "English", behaviorHints: { bingeGroup: "edition" }, ...extra });
const addon = (base, ...streams) => ({ transportUrl: base, addonName: base.toUpperCase(), streams });
function deferred() { let resolve; const promise = new Promise((done) => { resolve = done; }); return { promise, resolve }; }

/** A series whose episodes list `streamsOf(id)`; counts the stream lookups per episode. */
function fixture(streamsOf) {
  const calls = new Map();
  globalThis.detailFixture = {
    meta: async () => series,
    refreshes: [],
    fetchStreams: (id, listing) => {
      if (listing?.refind) globalThis.detailFixture.refreshes.push(id);
      calls.set(id, (calls.get(id) ?? 0) + 1);
      return Promise.resolve(streamsOf(id));
    },
    played: [],
    skipRequests: [], skipDeliveries: 0,
    closed: 0,
    account: 1,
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

const HELD_NOTE = "A matching source could not be verified, so playback did not start on its own. Pick a source below.";

/** The polite status region the page reads its notes out through, outside the page itself. */
function statusRegion() {
  return dom.document.body.children.find((node) => node.getAttribute("role") === "status" && node.getAttribute("aria-live") === "polite") ?? null;
}

test("Watch skips NZB-only results and explains a stalled movie separately from next-episode matching", async () => {
  const source = row("film", "Usenet 1080p WEB-DL");
  const archive = { name: "Usenet 2160p", nzbUrl: "https://index.invalid/film.nzb" };
  const f = fixture(() => [addon("a", archive, source)]);
  f.meta = async id => ({ id, type: "movie", name: "Harbour" });
  const host = newHost();
  const message = "This source stopped loading. Pick another below or refresh sources.";
  try {
    await openDetail(host, [], "movie", "tt9"); await flush();
    await action("play-best");
    assert.equal(f.played.length, 1);
    assert.equal(f.played[0].url, source.url);
    assert.deepEqual(f.played[0].options.fallbacks, [source.url]);
    mock.timers.enable({ apis: ["setTimeout"] });
    try {
      f.played[0].options.continuity.choose("stall");
      assert.equal(f.closed, 1);
      assert.ok(host.innerHTML.includes(message));
      assert.ok(!host.innerHTML.includes(HELD_NOTE));
      assert.match(host.innerHTML, /data-action="refresh-sources"/);
      assert.equal(dom.document.activeElement, host.querySelector('[data-action="play-stream"]'));
      mock.timers.tick(100);
      assert.equal(statusRegion().textContent, message);
    } finally {
      mock.timers.reset();
    }
    await action("refresh-sources"); await flush();
    assert.equal(f.calls("tt9"), 2);
    assert.ok(!host.innerHTML.includes(message));
    assert.equal(statusRegion().textContent, "");
    assert.equal(f.played.length, 1);
  } finally {
    closeDetail();
  }
});

test("a queued source warning expires with its title or profile", async () => {
  for (const change of ["title", "account"]) {
    const f = fixture(id => [addon("a", row(id, "Usenet 1080p WEB-DL"))]);
    try {
      await watchEpisode(newHost(), 1);
      mock.timers.enable({ apis: ["setTimeout"] });
      try {
        f.played[0].options.continuity.choose("stall");
        const pending = statusRegion();
        assert.ok(pending);
        if (change === "title") await openDetail(newHost(), [], "series", series.id);
        else f.account++;
        mock.timers.tick(100);
        assert.equal(pending.textContent, "", change);
        assert.equal(statusRegion()?.textContent ?? "", "");
      } finally {
        mock.timers.reset();
      }
    } finally {
      closeDetail();
    }
  }
});

/** The player reports a source's first frame, with its decoded picture. */
function firstFrame(f, at, width, height) {
  const { url, options } = f.played[at];
  options.onSourceOutcome(url, { kind: "played", width, height });
}

test("Detail honours a retry opt-out during play and on Next without disabling a verified next episode", async () => {
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  await watchEpisode(newHost(), 1);
  const start = f.played[0].options;
  assert.equal(start.badSourceAutoRetry(), true);
  const { activeProfile } = await import("./profiles.ts");
  const { badSourceAutoRetrySetting } = await import("./badSourceAutoRetry.ts");
  const active = activeProfile();
  const setting = () => badSourceAutoRetrySetting(active.id, active.nativeBinding);
  try {
    assert.ok(setting().toggle());
    assert.equal(start.badSourceAutoRetry(), false);
    assert.equal(start.continuity.automatic(), true);
    firstFrame(f, 0, 1920, 1080);
    start.onPrepareNextEpisode();
    await flush();
    start.onNextEpisode();
    assert.equal(f.played.length, 2);
    assert.equal(f.played[1].options.badSourceAutoRetry(), false);
    assert.equal(f.played[1].options.continuity.automatic(), true);
    assert.equal(start.badSourceAutoRetry(), false);
  } finally {
    if (setting()?.enabled === false) setting().toggle();
    closeDetail();
  }
});

test("the player's ask finds the next episode's sources once, opens no link and changes nothing on screen", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  const prepare = f.played[0].options.onPrepareNextEpisode;
  assert.deepEqual(f.played[0].options.subtitleEpisode, { season: 1, episode: 1 });
  assert.equal(typeof prepare, "function");
  const before = host.innerHTML;
  prepare(); prepare(); await flush();
  prepare(); await flush();
  assert.equal(f.calls("tt7:1:2"), 1, "asked three times, looked up once");
  assert.equal(f.played.length, 1, "nothing plays");
  assert.equal(host.innerHTML, before);
  closeDetail();
});

for (const side of [0, 1]) {
  test("next play and source preparation require matching provider identity on row " + side, async () => {
    const parent = "custom:555";
    for (const change of [{ id: "custom:123:1:" + (side + 1) }, { id: parent + ":4:7" },
      { id: parent + ":1:" + (side + 1) + ":extra" }, { behaviorHints: { parentId: "custom:123" } },
      { behaviorHints: { season: 4, episode: 7 } }, { behavior_hints: { video_id: "another" } }]) {
      const videos = [1, 2].map(episode => ({ id: parent + ":1:" + episode, season: 1, episode }));
      Object.assign(videos[side], change);
      const reads = [];
      const f = fixture(id => {
        reads.push(id);
        return [addon("a", row(id, "A 1080p WEB-DL"))];
      });
      f.meta = async () => ({ ...series, id: parent, videos });
      try {
        await openDetail(newHost(), [], "series", parent);
        await action("open-episode", { videoId: videos[0].id });
        await flush();
        await action("play-best");
        await flush();
        assert.equal(f.played.length, 1, "manual selection remains available");
        firstFrame(f, 0, 1920, 1080);
        const options = f.played[0].options;
        assert.ok(!options.upNext?.automatic());
        options.onPrepareNextEpisode?.();
        await flush();
        options.onNextEpisode?.();
        await flush();
        assert.ok(!reads.includes(videos[1].id));
        assert.equal(f.played.length, 1);
      } finally {
        closePlayer();
        closeDetail();
      }
    }
  });
}

test("system Next retains only a confirmed and still-owned episode from Detail", async () => {
  for (const mode of ["normal", "gap", "last", "stale episode", "stale viewer", "closed"]) {
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
    if (mode === "gap") f.meta = async () => ({ ...series, videos: [series.videos[0], series.videos[2]] });
    try {
      await watchEpisode(newHost(), mode === "last" ? 3 : 1);
      const { url, options } = f.played[0];
      if (mode === "gap" || mode === "last") {
        assert.equal(options.systemNextAllowed, undefined, mode);
        if (mode === "gap") assert.equal(typeof options.onNextEpisode, "function", "the manual chooser survives");
        continue;
      }
      assert.equal(options.systemNextAllowed(url), true, mode);
      assert.equal(options.systemNextAllowed("https://media.invalid/unknown"), false);
      assert.equal(f.calls("tt7:1:2"), 0, "eligibility never opens a new lookup");
      if (mode === "normal") {
        firstFrame(f, 0, 1920, 1080);
        options.onPrepareNextEpisode();
        await flush();
        options.onNextEpisode();
        assert.equal(f.played[1].options.item.resumeId, "tt7:1:2");
        assert.equal(f.calls("tt7:1:2"), 1, "the same manual action reuses the prepared listing");
      } else {
        if (mode === "stale episode") options.browse.episodes()[1].episode = 9;
        if (mode === "stale viewer") f.account++;
        if (mode === "closed") closePlayer();
        assert.equal(options.systemNextAllowed(url), false, mode);
        assert.equal(f.calls("tt7:1:2"), 0, mode);
      }
    } finally { closeDetail(); }
  }
});

test("system Next refresh leaves the episode sequence alone and confirms the exact order on dispatch", async () => {
  for (const duplicate of [0, 1]) {
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
    try {
      await watchEpisode(newHost(), 1);
      const { url, options } = f.played[0];
      const episodes = options.browse.episodes();
      const unrelated = episodes[2];
      let id = unrelated.id;
      let reads = 0;
      Object.defineProperty(unrelated, "id", { get() { reads++; return id; } });

      for (let tick = 0; tick < 50; tick++) assert.equal(options.systemNextAllowed(url, false), true);
      assert.equal(reads, 0, "holding the same target never enumerates unrelated episodes");
      assert.equal(options.systemNextAllowed(url, true), true);
      assert.ok(reads > 0, "a real press confirms the complete episode sequence");

      id = episodes[duplicate].id;
      assert.equal(options.systemNextAllowed(url, true), false, "an in-place duplicate makes the press ambiguous");
      reads = 0;
      assert.equal(options.systemNextAllowed(url, false), false, "a rejected sequence cannot register on the next tick");
      assert.equal(reads, 0);
      assert.equal(f.calls("tt7:1:2"), 0);
      assert.equal(f.played.length, 1);
      assert.equal(typeof options.onNextEpisode, "function", "the manual selection path is retained");
    } finally { closeDetail(); }
  }
});

test("the last episode has no next one to prepare", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"))]);
  await watchEpisode(newHost(), 3);
  assert.equal(f.played[0].options.onPrepareNextEpisode, undefined);
  closeDetail();
});

test("episode query coordinates gate both the watched file and the next preload", async () => {
  const failures = [];
  for (const [outgoing, incoming, ok] of [
    ["s=1&e=1", "season=1&e=2&expires=9999999999", true],
    ["s=1&episode=1&e=1099999999", "s=1&episode=2&e=9999999999", true],
    ["s=1&e=2", "season=1&episode=2", false],
    ["season=1&episode=1", "season=1&episode=3", false],
    ["s=1&e=1", "s=1&e=2&filename=Show.S01E03.mp4", false],
    ["s=1&e=1", "name=Show.S01E02.mp4&file=Show.S01E03.mp4", false],
    ["s=1&e=1&path=Show%2FS01E02.mp4", "s=1&e=2", false],
    ["s=1&e=1", "name=Harbour.S01E02.mp4", true],
    ["s=1&e=1", "name=Show.S01E02.mp4", false],
    ["s=opaque", "s=nextsig&e=4102444800", true],
    ["s=1&e=1", "s=opaque&e=2", false],
    ["s=1&e=1", "s=opaque&season=1&episode=2", false],
    ["s=1&e=1", "s=2&e=2", false],
    ["s=1&e=1", "s=1&e=2&episode=2", false],
    ["s=1&e=1", "s=1&e=2&expires=1099999999", false],
    ["s=1&e=1", "s=1&episode=2&e=1099999999", false],
  ]) {
    const from = row("tt7:1:1", "A 1080p WEB-DL"), next = row("tt7:1:2", "A 1080p WEB-DL");
    from.url += "?" + outgoing;
    next.url += "?" + incoming;
    const f = fixture(id => [addon("a", id.endsWith(":1") ? from : next)]);
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 1920, 1080);
      const start = f.played[0].options;
      start.onPrepareNextEpisode(); await flush();
      const offer = await start.onPreloadNextEpisode();
      if (offer?.url !== (ok ? next.url : undefined)) failures.push(["preload", outgoing, incoming]);
      if (ok && (!offer?.current() || !offer.retained())) failures.push(["retention", outgoing, incoming]);
      start.onNextEpisode(); await flush();
      if (f.played[1]?.url !== (ok ? next.url : undefined)) failures.push(["play", outgoing, incoming]);
      if (ok) assert.equal(f.calls("tt7:1:2"), 1);
    } finally { closeDetail(); }
  }
  assert.deepEqual(failures, []);
});

test("moving on to a prepared episode plays it at once, with no second lookup", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  firstFrame(f, 0, 1920, 1080);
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

for (const mode of ["cold", "pending", "warm"]) {
  test(mode + " Next dispatches before ranking unrelated manual choices and keeps them available", async () => {
    const next = "tt7:1:2";
    let descriptions = 0, atLaunch;
    const other = row(next, "B 2160p WEB-DL");
    Object.defineProperty(other, "description", { get() { descriptions++; return "English"; } });
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL")), ...(id === next ? [addon("b", other)] : [])]);
    const host = newHost();
    try {
      await watchEpisode(host, 1);
      firstFrame(f, 0, 1920, 1080);
      const play = f.played[0].options;
      if (mode !== "cold") play.onPrepareNextEpisode();
      if (mode === "warm") await flush();
      descriptions = 0;
      f.onPlay = () => { atLaunch = descriptions; };
      play.onNextEpisode();
      if (mode !== "warm") await flush();
      assert.equal(f.played[1]?.url, row(next, "A 1080p WEB-DL").url);
      assert.equal(atLaunch, 0, "unrelated descriptions belong to the manual picker");
      await flush();
      assert.match(host.innerHTML, /Episode 2/);
      assert.equal(f.played[1].options.onShowSources(), true);
      assert.deepEqual(host.querySelectorAll(".stream").map(node => node.dataset.base), ["a", "b"]);
      assert.equal(f.calls(next), 1);
    } finally { closeDetail(); }
  });
}

test("a detached Detail host cannot dispatch a prepared Next", async () => {
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  try {
    await watchEpisode(host, 1);
    firstFrame(f, 0, 1920, 1080);
    const play = f.played[0].options;
    play.onPrepareNextEpisode(); await flush();
    host.remove();
    play.onNextEpisode();
    await flush();
    assert.equal(f.played.length, 1);
    assert.equal(f.calls("tt7:1:2"), 1);
  } finally { closeDetail(); }
});

test("moving on while the lookup is still out waits for it rather than asking again", async () => {
  const pending = deferred();
  const f = fixture((id) => (id === "tt7:1:2" ? pending.promise : [addon("a", row(id, "A 1080p WEB-DL"))]));
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1080);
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

for (const retired of [false, true]) {
  test("a joined empty Next " + (retired ? "dies with its viewer" : "goes straight to its one fresh search"), async () => {
    const next = "tt7:1:2", pending = deferred();
    const f = fixture(id => id === next && f.calls(id) === 1 ? pending.promise : [addon("a", row(id, "A 1080p WEB-DL"))]);
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 1920, 1080);
      const play = f.played[0].options;
      play.onPrepareNextEpisode();
      play.onNextEpisode(); await flush();
      assert.equal(f.calls(next), 1);
      if (retired) f.account++;
      pending.resolve([]); await flush(); await flush();
      assert.deepEqual(f.refreshes, retired ? [] : [next]);
      assert.equal(f.calls(next), retired ? 1 : 2);
      assert.equal(f.played.length, retired ? 1 : 2);
      if (!retired) assert.equal(f.played[1].url, row(next, "A 1080p WEB-DL").url);
    } finally { closeDetail(); }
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
    firstFrame(f, 0, 1920, 1080);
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

test("cold Next re-finds only the missed episode and keeps the quality floor", async () => {
  let reads = 0;
  const next = "tt7:1:2";
  const f = fixture(id => [addon("a", row(id, id === next && ++reads === 1 ? "A 720p WEB-DL" : "A 1080p WEB-DL"))]);
  try {
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    f.played[0].options.onNextEpisode(); await flush(); await flush();
    assert.deepEqual(f.refreshes, [next]);
    assert.equal(f.calls(next), 2);
    assert.equal(f.played.length, 2);
    assert.equal(f.played[1].url, row(next, "A 1080p WEB-DL").url);
  } finally { closeDetail(); }
});

test("after a long pause a stale prepare and an empty cold lookup get one fresh discovery", async t => {
  t.mock.timers.enable({ apis: ["Date"], now: 4_000_000 });
  let reads = 0;
  const next = "tt7:1:2";
  const f = fixture(id => id === next && ++reads === 2 ? [] :
    [addon("a", row(id, reads === 1 ? "A 1080p WEB-DL old" : "A 1080p WEB-DL"))]);
  try {
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    const { onPrepareNextEpisode, onNextEpisode } = f.played[0].options;
    onPrepareNextEpisode(); await flush();
    t.mock.timers.tick(45 * 60_000);
    onNextEpisode(); await flush(); await flush();
    assert.equal(f.calls(next), 3);
    assert.deepEqual(f.refreshes, [next]);
    assert.equal(f.played.length, 2);
    assert.equal(f.played[1].url, row(next, "A 1080p WEB-DL").url);
  } finally { closeDetail(); }
});

test("explicit audio and a season pack select the exact episode across warm and cold handoffs", async () => {
  for (const warm of [true, false]) {
    const f = fixture(id => {
      const member = "Harbour.S01E0" + id.slice(-1) + ".2160p.WEB-DL.mkv";
      const offer = row(id, "A 2160p WEB-DL", {
        behaviorHints: { bingeGroup: "edition", filename: member },
        description: ["Audio: ENG", "Harbour.S01E01-E10", member].join("\n"),
      });
      return [addon("a", offer)];
    });
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 3840, 2160);
      const start = f.played[0].options;
      if (warm) {
        start.onPrepareNextEpisode();
        const candidate = await start.onPreloadNextEpisode();
        assert.equal(candidate?.episodeId, "tt7:1:2");
        assert.equal(candidate.current(), true);
      }
      start.onNextEpisode(); await flush(); await flush();
      assert.deepEqual(f.refreshes, []);
      assert.equal(f.calls("tt7:1:2"), 1);
      assert.equal(f.played.length, 2);
      assert.equal(f.played[1].url, row("tt7:1:2", "A 2160p WEB-DL").url);
    } finally { closeDetail(); }
  }
});

test("a newly recognised track on episode one never authorises episode three in the second slot", async () => {
  const f = fixture(id => {
    const member = id.endsWith(":1") ? "Harbour.S01E01.2160p.mkv" : "Harbour.S01E03.2160p.mkv";
    const name = id.endsWith(":1") ? "A 2160p" : "A 2160p English";
    return [addon("a", row(id, name, { behaviorHints: { bingeGroup: "edition", filename: member },
      description: ["Audio: ENG", "Harbour.S01E01-E10", member].join("\n") }))];
  });
  try {
    const host = newHost();
    await watchEpisode(host, 1);
    firstFrame(f, 0, 3840, 2160);
    const start = f.played[0].options;
    assert.equal(await start.onPreloadNextEpisode(), null);
    start.onNextEpisode(); await flush(); await flush();
    assert.deepEqual(f.refreshes, ["tt7:1:2"]);
    assert.equal(f.played.length, 1);
    assert.match(host.innerHTML, /Episode 2/);
  } finally { closeDetail(); }
});

test("no match then empty recovery leaves Refresh focused on the incoming episode, without autoplaying again", async () => {
  const next = "tt7:1:2";
  const message = "No playable source for the next episode. Refresh sources to try again.";
  let reads = 0;
  const f = fixture(id => {
    if (id === next && ++reads === 1) {
      return [addon("a", ...Array.from({ length: 62 }, (_, i) => row(id, `A 720p WEB-DL ${i}`)))];
    }
    if (id === next && reads === 2) return [];
    return [addon("a", row(id, "A 1080p WEB-DL"))];
  });
  const host = newHost();
  try {
    await watchEpisode(host, 1);
    firstFrame(f, 0, 1920, 1080);
    mock.timers.enable({ apis: ["setTimeout"] });
    try {
      f.played[0].options.onNextEpisode(); await flush(); await flush();
      assert.deepEqual(f.refreshes, [next]);
      assert.equal(f.played.length, 1);
      assert.equal(f.closed, 1);
      assert.match(host.innerHTML, /Episode 2/);
      assert.doesNotMatch(host.innerHTML, /720p/);
      const refresh = host.querySelector('[data-action="refresh-sources"]');
      assert.ok(refresh);
      assert.equal(dom.document.activeElement === refresh, true, "Refresh should receive focus");
      assert.ok(host.innerHTML.includes(message));
      mock.timers.tick(100);
      assert.equal(statusRegion()?.textContent, message);
    } finally { mock.timers.reset(); }
    await action("refresh-sources"); await flush();
    assert.deepEqual(f.refreshes, [next, next]);
    assert.equal(f.calls(next), 3);
    assert.equal(f.played.length, 1, "a manual refresh only lists sources");
    assert.ok(!host.innerHTML.includes(message));
    assert.equal(statusRegion()?.textContent ?? "", "");
    await action("play-best"); await flush();
    assert.equal(f.played[1].url, row(next, "A 1080p WEB-DL").url);
  } finally { closeDetail(); }
});

test("an empty Next never loops, and leaving during the fresh query cannot start playback", async () => {
  for (const leave of [false, true]) {
    let reads = 0;
    const pending = deferred();
    const next = "tt7:1:2";
    const f = fixture(id => id !== next ? [addon("a", row(id, "A 1080p WEB-DL"))] :
      (++reads === 2 && leave ? pending.promise : []));
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 1920, 1080);
      f.played[0].options.onNextEpisode(); await flush(); await flush();
      assert.deepEqual(f.refreshes, [next]);
      if (leave) {
        f.account++;
        pending.resolve([addon("a", row(next, "A 1080p WEB-DL"))]);
        await flush();
      }
      assert.equal(f.calls(next), 2);
      assert.equal(f.played.length, 1);
    } finally { closeDetail(); }
  }
});

test("a URL without exact file identity keeps alternatives off the automatic retry chain", async () => {
  const f = fixture((id) => [addon("a", row(id, "A 1080p WEB-DL"), row(id, "A 720p WEB-DL"))]);
  await watchEpisode(newHost(), 1);
  const { fallbacks, sourceFacts } = f.played[0].options;
  assert.deepEqual(fallbacks, [f.played[0].url]);
  assert.deepEqual(sourceFacts.get(f.played[0].url), { resolution: 1080, p2p: false });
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
  await handleDetailClick(host.querySelector('[data-action="play-stream"][data-base="a"][data-index="0"]'));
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
  const host = newHost();
  await openDetail(host, [], "series", series.id);
  await action("open-episode", { videoId: "tt7:1:1" }); await flush();
  await action("toggle-sources");
  await handleDetailClick(host.querySelector('[data-action="play-stream"][data-base="a"][data-index="0"]'));
  assert.equal(f.played[0].url, "https://media.invalid/shared");
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played[1].url, "https://media.invalid/tt7:1:2/A%201080p%20WEB-DL");
  closeDetail();
});

test("duplicate fallback URLs outside the installation never enter the chain", async () => {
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
  assert.equal(sourceFacts.has("https://media.invalid/shared"), false);
  assert.deepEqual(fallbacks, [f.played[1].url]);
  closeDetail();
});

test("with nothing as good as the source watched, the next episode does not start: its sources are shown", async t => {
  // Torrent rows count as playable only once the desktop shell's streaming server is known.
  const location = globalThis.location;
  globalThis.location = { origin: "https://web.vortx.tv" };
  t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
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
    assert.match(host.innerHTML, /A matching source could not be verified, so playback did not start on its own\. Pick a source below\./);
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
  await handleDetailClick(host.querySelector('[data-action="play-stream"][data-base="a"][data-index="0"]'));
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
  assert.deepEqual(fallbacks.map((url) => sourceFacts.get(url).resolution), [1080]);
  closeDetail();
});

for (const label of [480, 540, 576]) test(`a decoded 576p episode continues on the same release labelled ${label}p`, async () => {
  const f = fixture((id) => [addon("a", row(id, id === "tt7:1:1" ? "A 576p WEB-DL" : `A ${label}p WEB-DL`))]);
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 720, 576);
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played.length, 2);
  assert.equal(f.played[1].url, `https://media.invalid/tt7:1:2/A%20${label}p%20WEB-DL`);
  assert.equal(f.closed, 0);
  closeDetail();
});

test("a decoded 576p episode does not roll on to a 360p source", async () => {
  const f = fixture((id) => [addon("a", row(id, id === "tt7:1:1" ? "A 576p WEB-DL" : "A 360p WEB-DL"))]);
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
  // A lower picture does not reach the outcome callback. The player asks the viewer to choose again.
  assert.equal(f.played[1].options.continuity.minimumHeight, 1080);
  f.played[1].options.continuity.choose();
  f.played[1].options.onNextEpisode(); await flush();
  assert.equal(f.played.length, 2);
  assert.equal(f.calls("tt7:1:3"), 0);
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
  // Minutes in the 1080p source fails. Its lower alternative is manual only.
  const fallback = options.fallbacks.find((candidate) => candidate.includes("A%20720p"));
  assert.equal(fallback, undefined);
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

test("a viewer refresh retires the prior play even with a prepared episode", async () => {
  const slow = deferred();
  let refreshing = false;
  const f = fixture((id) => (id === "tt7:1:1" && refreshing ? slow.promise : [addon("a", row(id, "A 1080p WEB-DL"))]));
  const host = newHost();
  await watchEpisode(host, 1);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onPrepareNextEpisode(); await flush();
  // The viewer asks for episode 1's sources again; that lookup is still out when episode 2 is moved on to.
  refreshing = true;
  void action("refresh-sources"); await flush();
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played.length, 1, "the viewer’s refresh retires the delayed Next");
  slow.resolve([addon("a", row("tt7:1:1", "A 1080p WEB-DL"))]); await flush(); await flush();
  await action("play-best");
  assert.equal(f.played.at(-1).url, "https://media.invalid/tt7:1:1/A%201080p%20WEB-DL", "Watch still plays the refreshed episode");
  closeDetail();
});

const proved = (id, name = "1080p English WEB-DL", release = "edition") =>
  row(id, name, { description: "", behaviorHints: { bingeGroup: release } });

test("100 orders keep the exact installation, cut, instant tier, language and real floor before ranking", async t => {
  t.after(() => { globalThis.detailSettings = {}; });
  const host = newHost();
  const base = proved("chosen");
  const group = (transportUrl, ...streams) => ({ transportUrl, addonName: "Same name", streams });
  const failures = [];
  for (let run = 0; run < 100; run++) {
    const match = proved("good");
    const alternatives = [
      proved("wrong-cut", "2160p English REMUX", "other"),
      proved("wrong-language", "2160p Hindi REMUX"),
      proved("uncached", "2160p English uncached"),
      proved("lower", "720p English WEB-DL"),
      proved("missing-release", "2160p English WEB-DL", " "),
    ];
    // With the strict filter on, the last-language option is ineligible.
    globalThis.detailSettings = { preferredAudioOnly: run % 4 === 3 };
    if (run % 2 === 0) alternatives.push(match, proved("missing-audio", "2160p REMUX"),
      proved("unmeasured", "English WEB-DL"), proved("mixed", "2160p Hindi English"));
    for (let n = alternatives.length - 1; n > 0; --n) {
      const at = (run * 31 + n * 11) % (n + 1);
      [alternatives[n], alternatives[at]] = [alternatives[at], alternatives[n]];
    }
    const other = group("other", proved("higher", "2160p English REMUX"));
    const target = group("selected", ...alternatives);
    const f = fixture(id => id.endsWith(":1") ? [group("selected", base)] :
      run % 3 ? [other, target] : [target, other]);
    await watchEpisode(host, 1);
    firstFrame(f, 0, 1920, 1080);
    f.played[0].options.onPrepareNextEpisode();
    await flush();
    assert.equal(f.played.length, 1);
    f.played[0].options.onNextEpisode();
    await flush();
    const hasMatch = run % 4 !== 3;
    assert.equal(f.calls("tt7:1:2"), hasMatch ? 1 : 2);
    assert.deepEqual(f.refreshes, hasMatch ? [] : ["tt7:1:2"]);
    if (hasMatch) {
      const expected = run % 2 === 0 ? match : alternatives.find(row => row.name.includes("Hindi"));
      if (f.played.length !== 2 || f.played[1]?.url !== expected.url ||
        f.played[1]?.options.continuity?.minimumHeight !== 1080) failures.push(run);
    } else if (f.played.length !== 1 || !host.querySelector('[data-action="play-stream"]')) failures.push(run);
    closeDetail();
  }
  assert.equal(failures.length, 0, "no unauthorised switch and no avoidable hold");
});

test("same-episode fallback filters before URL dedup and requires proof of the exact file", async () => {
  const file = (id, extra = {}) => ({ ...proved(id, "1080p English cached"), infoHash: "a".repeat(40), fileIdx: 2, ...extra });
  const selected = file("chosen"), mirror = file("same-file");
  const groups = [
    addon("a", selected, file("different", { fileIdx: 1 }), file("other-hash", { infoHash: "b".repeat(40) }),
      file("other-language", { name: "1080p Hindi cached" }), file("other-release", { behaviorHints: { bingeGroup: "other" } }),
      file("uncached", { name: "1080p English uncached" }), file("opaque", { fileIdx: undefined }),
      file("lower", { name: "720p English cached" }), mirror),
    addon("b", file("other-install"), file("same-file", { name: "2160p English cached" })),
  ];
  const f = fixture(() => groups);
  const host = newHost();
  await openDetail(host, [], "series", series.id);
  await action("open-episode", { videoId: "tt7:1:1" });
  await action("toggle-sources");
  await handleDetailClick(host.querySelector('[data-action="play-stream"][data-base="a"][data-index="0"]'));
  const { options } = f.played[0];
  assert.deepEqual(options.fallbacks, [selected.url, mirror.url]);
  assert.equal(options.sourceFacts.get(mirror.url).resolution, 1080);
  closeDetail();
});

test("a late browser ending cannot replace an episode the viewer has reopened", async () => {
  const f = fixture(id => [addon("a", proved(id))]);
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1080);
  await action("close-episode");
  await action("open-episode", { videoId: "tt7:1:1" });
  f.played[0].options.onPrepareNextEpisode();
  f.played[0].options.onNextEpisode();
  await flush();
  assert.equal(f.calls("tt7:1:2"), 0);
  closeDetail();
});

for (const change of ["account", "audio preference", "audio only", "offline"]) {
  test("a pending episode lookup rechecks " + change + " before dispatch", async () => {
    const pending = deferred();
    const f = fixture(id => id.endsWith(":1") ? [addon("a", proved(id))] : pending.promise);
    const host = newHost();
    try {
      await watchEpisode(host, 1);
      firstFrame(f, 0, 1920, 1080);
      const play = f.played[0].options;
      play.onPrepareNextEpisode();
      play.onNextEpisode();
      if (change === "account") f.account++;
      if (change.startsWith("audio ")) globalThis.detailSettings = { audioLang: "hi", preferredAudioOnly:change === "audio only" };
      if (change === "offline") Object.defineProperty(navigator, "connection", { value: { type: "none" }, configurable: true });
      pending.resolve([addon("a", proved("next"))]);
      await flush();
      assert.equal(f.calls("tt7:1:2"), 1);
      if (change === "audio preference") {
        assert.equal(f.played.length, 2, "a preference alone still allows the only matching release");
        assert.equal(f.played[1].url, proved("next").url);
        return;
      }
      assert.equal(f.played.length, 1);
      if (change === "offline") assert.ok(host.querySelector('[data-action="play-stream"]'));
      if (change === "account") assert.equal(host.querySelector('[data-action="play-best"]'), null);
      if (change === "audio only") {
        assert.equal(host.querySelector('[data-action="play-stream"]'), null);
        assert.ok(host.querySelector('[data-action="show-filtered"]'));
      }
    } finally {
      delete navigator.connection;
      delete globalThis.detailSettings;
      closeDetail();
    }
  });
}

test("Next waits for the adjacent release in UTC without skipping it or blocking manual selection", async t => {
  const now = Date.parse("2027-02-03T00:00:00Z");
  t.mock.method(Date, "now", () => now);
  for (const released of ["2027-02-04", "2027-02-02T19:00:00.500-05:00", "2027-02-03T05:30:01+05:30",
    "2026-02-29", "TBA", "2027-02-03T00:00:00", "2027-02-03T00:00:00Z trailing",
    42, false, { date: "2020-01-01" }, ["2020-01-01"]]) {
    const f = fixture(id => [addon("a", proved(id))]);
    const [one, two, three] = series.videos;
    f.meta = async () => ({ ...series, videos: [one, { ...two, released }, three] });
    const host = newHost();
    await watchEpisode(host, 1);
    firstFrame(f, 0, 1920, 1080);
    const options = f.played[0].options;
    assert.equal(options.onPrepareNextEpisode, undefined, JSON.stringify(released));
    assert.equal(options.onPreloadNextEpisode, undefined, JSON.stringify(released));
    options.onNextEpisode();
    await flush();
    assert.equal(f.played.length, 1);
    assert.equal(f.calls(two.id) + f.calls(three.id), 0);
    await action("open-episode", { videoId: two.id }); await flush();
    assert.equal(f.calls(two.id), 1);
    closeDetail();
  }
  for (const released of [undefined, null, "", "2027-02-03", "2027-02-02T19:00:00-05:00", "2027-02-03T05:30:00+05:30"]) {
    const f = fixture(id => [addon("a", proved(id))]);
    const [one, two] = series.videos;
    f.meta = async () => ({ ...series, videos: [one, { ...two, released }] });
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    f.played[0].options.onPrepareNextEpisode();
    await flush();
    assert.equal(f.calls(two.id), 1);
    closeDetail();
  }
});

for (const ambiguous of ["missing-season", "duplicate", "gap"]) {
  test("ambiguous episode metadata opens the episode list without a guessed play: " + ambiguous, async () => {
    const f = fixture(id => [addon("a", proved(id))]);
    const [one, two, three] = series.videos;
    const videos = ambiguous === "missing-season" ? [one, { ...two, season: undefined }, three] :
      ambiguous === "duplicate" ? [one, two, { ...two, id: "other-cut" }] : [one, three];
    f.meta = async () => ({ ...series, videos });
    const host = newHost();
    await watchEpisode(host, 1);
    firstFrame(f, 0, 1920, 1080);
    f.played[0].options.onPrepareNextEpisode?.();
    f.played[0].options.onNextEpisode();
    await flush();
    assert.equal(f.played.length, 1);
    assert.equal(f.closed, 1);
    assert.equal(f.calls(three.id) + f.calls(two.id), 0);
    assert.ok(host.querySelector('[data-action="open-episode"]'));
    closeDetail();
  });
}

test("the highest measured picture stays the floor when the video grows after its first frame", async () => {
  const f = fixture(id => [addon("a", proved(id))]);
  const host = newHost();
  await watchEpisode(host, 1);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.continuity.measured(3840, 2160);
  f.played[0].options.onNextEpisode();
  await flush();
  assert.equal(f.played.length, 1);
  assert.ok(host.querySelector('[data-action="play-stream"]'));
  closeDetail();
});

test("the next listing cannot replay the completed URL as a new episode", async () => {
  const host = newHost();
  const f = fixture(() => [addon("a", proved("same"))]);
  await watchEpisode(host, 1);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode();
  await flush();
  assert.equal(f.played.length, 1);
  assert.ok(host.querySelector('[data-action="play-stream"]'));
  closeDetail();
});

test("several small episode crops cannot ratchet down the original picture", async () => {
  const f = fixture(id => [addon("a", proved(id, "2160p English WEB-DL"))]);
  try {
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 3840, 1744);
    f.played[0].options.onNextEpisode();
    await flush();
    const second = f.played[1].options;
    assert.equal(second.continuity.minimumHeight, 1744);
    second.continuity.measured(3840, 1740);
    firstFrame(f, 1, 3840, 1740);
    second.onNextEpisode();
    await flush();
    assert.equal(f.played[2].options.continuity.minimumHeight, 1744);
    assert.equal(f.played[2].options.continuity.minimumFloor, 2160);
  } finally { closeDetail(); }
});

test("a width-only rise carries the decoded class and cropped height into the next play", async () => {
  const f = fixture(id => [addon("a", proved(id, "2160p English WEB-DL"))]);
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1600);
  f.played[0].options.continuity.measured(3840, 1600);
  f.played[0].options.onNextEpisode();
  await flush();
  assert.equal(f.played[1].options.continuity.minimumHeight, 1600);
  assert.equal(f.played[1].options.continuity.minimumFloor, 2160);
  closeDetail();
});

test("bubbled player speed, subtitle and timing actions leave playback and Next current", async () => {
  const f = fixture(id => [addon("a", proved(id))]);
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1080);
  const play = f.played[0].options;
  for (const name of ["player-speed", "player-subtitle", "player-timing", "player-audio"]) {
    const menu = dom.document.createElement("div");
    menu.innerHTML = '<button data-action="' + name + '">Option</button>';
    const target = menu.querySelector("button");
    menu.innerHTML = "";
    assert.equal(await handleDetailClick(target), false);
    assert.equal(play.continuity.current(), true, name);
  }
  play.onNextEpisode();
  await flush();
  assert.equal(f.played.length, 2);
  closeDetail();
});

test("the next episode cannot reuse the mirror just watched after it drops its file identity", async () => {
  const file = id => ({ ...proved(id, "1080p English cached"), infoHash: "a".repeat(40), fileIdx: 2 });
  const a = file("a"), b = file("b");
  const f = fixture(id => id.endsWith(":1") ? [addon("a", a, b)] : [addon("a", proved("b", "1080p English cached"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  const { options } = f.played[0];
  assert.deepEqual(options.fallbacks, [a.url, b.url]);
  for (const stream of [a, b]) options.onSourceOutcome(stream.url, { kind: "played", width: 1920, height: 1080 });
  options.onNextEpisode();
  await flush();
  assert.equal(f.played.length, 1);
  assert.ok(host.querySelector('[data-action="play-stream"]'));
  closeDetail();
});

test("automatic quality check applies to Watch, preparation and Next, preserving manual rows", async t => {
  globalThis.detailLocal = { guardAutoQuality: true };
  globalThis.detailSettings = { preferredQuality: 720 };
  t.after(() => { closeDetail(); delete globalThis.detailLocal; delete globalThis.detailSettings; });
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const f = fixture(id => [addon("a", row(id, "480p"), ...(id.endsWith(":1") ? [row(id, "1080p")] : []))]);
  const host = newHost();
  await watchEpisode(host, 1);
  assert.equal(f.played[0].url, row("tt7:1:1", "1080p").url);
  assert.match(host.textContent, /1 of 2 pass the automatic quality check/);
  firstFrame(f, 0, 720, 480);
  f.played[0].options.onPrepareNextEpisode(); await flush();
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played.length, 1);
  assert.match(host.textContent, /No source passes the automatic quality check/);
  t.mock.timers.tick(100);
  assert.match(statusRegion().textContent, /SD and cinema/);
  assert.equal(host.querySelector('[data-action="play-best"]'), null);
  await action("play-best");
  assert.equal(f.played.length, 1);
  await handleDetailClick(host.querySelector('[data-action="play-stream"]'));
  assert.equal(f.played[1].url, row("tt7:1:2", "480p").url);
});

test("automatic guard excludes a tagged mirror even when it shares the exact media file", async t => {
  globalThis.detailLocal = { guardAutoQuality: true };
  t.after(() => { closeDetail(); delete globalThis.detailLocal; });
  const file = (id, label) => ({ ...proved(id, label), infoHash: "a".repeat(40), fileIdx: 2 });
  const good = file("one", "1080p English cached"), mirror = file("two", "1080p English cached"),
    cam = file("bad", "1080p English cached HDcam");
  const f = fixture(() => [addon("a", good, cam, mirror)]);
  await watchEpisode(newHost(), 1);
  assert.deepEqual(f.played[0].options.fallbacks, [good.url, mirror.url]);
  assert.equal(f.played[0].options.continuity.automatic(), true);
  globalThis.detailLocal.hideUnknownSize = true;
  assert.equal(f.played[0].options.continuity.automatic(), false, "newly excluded rows cannot re-enter during recovery");
});

test("a manual quality choice can start an SD source even when no automatic source remains", async t => {
  globalThis.detailLocal = { guardAutoQuality: true };
  t.after(() => { closeDetail(); delete globalThis.detailLocal; });
  const f = fixture(id => [addon("a", row(id, "480p"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  assert.equal(f.played.length, 0);
  assert.match(host.textContent, /No source passes the automatic quality check/);
  await action("toggle-picker");
  await handleDetailClick(host.querySelector('[data-action="picker-tier"]'));
  await handleDetailClick(host.querySelector('[data-action="play-variant"]'));
  assert.equal(f.played[0].url, row("tt7:1:1", "480p").url);
});

test("stated fields preview counts only playable rows after other saved filters, with overlap", async t => {
  globalThis.detailLocal = { hideUnknownSize: true, hideUnknownAudio: true };
  globalThis.detailSettings = { hideWords: "discard", hideUnknownResolution: true };
  t.after(() => { closeDetail(); delete globalThis.detailLocal; delete globalThis.detailSettings; });
  const f = fixture(id => [addon("a", { externalUrl: "https://example.invalid" }, row(id, "discard"),
    row(id, "1080p 2 GB"), row(id, "2160p", { description: "" }), row(id, "Unknown", { description: "" }))]);
  const host = newHost();
  await watchEpisode(host, 1);
  assert.equal(f.played[0].url, row("tt7:1:1", "1080p 2 GB").url);
  assert.match(host.textContent, /1 of 3 pass the stated details filters/);
  assert.match(host.textContent, /quality 1.*file size 2.*audio language 2.*overlap/i);
  await action("toggle-sources");
  assert.equal(host.querySelectorAll('[data-action="play-stream"]').length, 1);
  await action("show-filtered");
  assert.equal(host.querySelectorAll('[data-action="play-stream"]').length, 4);
  await action("play-best");
  assert.equal(f.played[1].url, f.played[0].url, "revealing rows cannot bypass saved filters for Watch");
});

test("fully hidden rows still explain missing details and can be revealed manually", async t => {
  globalThis.detailLocal = { hideUnknownSize: true };
  t.after(() => { closeDetail(); delete globalThis.detailLocal; });
  const f = fixture(id => [addon("a", row(id, "1080p"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  assert.equal(f.played.length, 0);
  assert.match(host.textContent, /0 of 1 pass the stated details filters/);
  await handleDetailClick(host.querySelector('[data-action="show-filtered"]'));
  await handleDetailClick(host.querySelector('[data-action="play-stream"]'));
  assert.equal(f.played.length, 1);
});

test("default-off guard leaves SD playable and the Watch label follows the actual preferred quality", async t => {
  globalThis.detailSettings = { preferredQuality: 720 };
  t.after(() => { closeDetail(); delete globalThis.detailSettings; });
  const f = fixture(id => [addon("a", row(id, "480p"), row(id, "1080p"))]);
  const host = newHost();
  await watchEpisode(host, 1);
  assert.equal(f.played[0].url, row("tt7:1:1", "480p").url);
  assert.match(host.querySelector('[data-action="play-best"]').textContent, /480p/);
  assert.doesNotMatch(host.textContent, /automatic quality check/);
});

test("a quality button cannot play another row after a newly enabled filter reindexes its tier", async t => {
  globalThis.detailLocal = {};
  t.after(() => { closeDetail(); delete globalThis.detailLocal; });
  const before = row("original", "1080p Remux"), after = row("replacement", "1080p WEB 4 GB");
  const f = fixture(() => [addon("a", before, after)]);
  const host = newHost();
  await openDetail(host, [], "series", series.id);
  await action("open-episode", { videoId: "tt7:1:1" }); await flush();
  await action("toggle-picker");
  await handleDetailClick(host.querySelector('[data-action="picker-tier"]'));
  const chosen = host.querySelector('[data-action="play-variant"]');
  assert.match(chosen.textContent, /Remux/i);
  globalThis.detailLocal.hideUnknownSize = true;
  await handleDetailClick(chosen);
  assert.equal(f.played.length, 0);
  const fresh = host.querySelector('[data-action="play-variant"]');
  assert.match(fresh.textContent, /WEB/);
  await handleDetailClick(chosen);
  assert.equal(f.played.length, 0, "a retired control cannot act on another draw");
  await handleDetailClick(fresh);
  assert.equal(f.played[0].url, after.url);
});

test("Detail forwards live and schedule hints separately from episode progress", async () => {
  for (const hint of [{ isLive: true }, { live: true }, { behaviorHints: { isLive: true } },
    { behaviorHints: { hasScheduledVideos: true } }, {}]) {
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
    f.meta = async () => ({ ...series, ...hint });
    await watchEpisode(newHost(), 1);
    const { live, item } = f.played[0].options;
    assert.equal(live, Object.keys(hint).length > 0);
    assert.deepEqual(item, { id: "tt7", type: "series", name: "Harbour", poster: undefined, resumeId: "tt7:1:1" });
    closeDetail();
  }
});

test("stall review binds the nearest compatible lower manual row and retains the played episode and time", async () => {
  const first = row("one", "1080p WEB-DL 4 GB");
  const lower = row("two", "720p WEB-DL 2 GB");
  const group = addon("a", first, lower, row("four", "480p 1 GB"));
  const f = fixture(() => [group]);
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1080);
  const start = f.played[0];
  assert.equal(start.url, first.url);
  assert.deepEqual(start.options.fallbacks, [first.url]);
  const offer = start.options.continuity.reviewLower(first.url, 1080);
  assert.equal(offer.resolution, 720);
  assert.equal(offer.current(), true);
  assert.equal(f.played.length, 1);
  assert.equal(f.calls("tt7:1:1"), 1);
  offer.play(72);
  assert.equal(f.played.length, 2);
  assert.equal(f.played[1].url, lower.url);
  assert.equal(f.played[1].options.item.resumeId, "tt7:1:1");
  assert.equal(f.played[1].options.startSeconds, undefined);
  assert.equal(f.played[1].options.continuity.requiredStart, 72);
  assert.equal(f.played[1].options.continuity.minimumFloor, null);
  assert.equal(f.calls("tt7:1:1"), 1);
  assert.equal(offer.current(), false);
  offer.play(76);
  assert.equal(f.played.length, 2);
  closeDetail();
});

test("a retired lower choice cannot follow a changed owner, listing, saved filter, language, run or episode", async () => {
  for (const reason of ["owner", "closed", "profile", "filter", "checks", "language", "row", "episode"]) {
    const first = row("one", "1080p WEB-DL");
    const second = row("two", "720p WEB-DL");
    const f = fixture(() => [addon("a", first, second)]);
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    const pick = f.played[0].options.continuity.reviewLower(first.url, 1080);
    assert.equal(pick.current(), true);
    if (reason === "owner") f.account++;
    if (reason === "closed") closePlayer();
    const { activeProfile } = await import("./profiles.ts");
    if (reason === "profile") activeProfile().kids = true;
    if (reason === "checks") f.checksRetired = true;
    if (reason === "filter") globalThis.detailSettings = { minResolution: 1080 };
    if (reason === "language") globalThis.detailSettings = { audioLang: "it" };
    if (reason === "row") second.url = first.url;
    if (reason === "episode") await action("open-episode", { videoId: "tt7:1:2" });
    assert.equal(pick.current(), false, reason);
    pick.play(100);
    if (reason === "profile") delete activeProfile().kids;
    assert.equal(f.played.length, 1, reason);
    delete globalThis.detailSettings;
    closeDetail();
  }
});

test("a live marker on one original episode leaves its adjacent VOD episodes at their usual speed", async () => {
  for (const hint of [{ isLive: true }, { live: true }, { behaviorHints: { isLive: true } },
    { behaviorHints: { hasScheduledVideos: true } }, { type: "channel" }]) {
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
    f.meta = async () => ({ ...series, videos: series.videos.map(v => v.episode === 2 ? { ...v, ...hint } : v) });
    await watchEpisode(newHost(), 1);
    for (const n of [2, 3]) {
      await action("open-episode", { videoId: "tt7:1:" + n }); await flush();
      await action("play-best");
    }
    assert.deepEqual(f.played.map(play => play.options.live), [false, true, false]);
    assert.deepEqual(f.played[1].options.item, { id: "tt7", type: "series", name: "Harbour", poster: undefined, resumeId: "tt7:1:2" });
    closeDetail();
  }
});

test("offer excludes ambiguous, unready, unknown, equally large and unrelated sources", async () => {
  for (const reason of ["unknown", "larger", "duplicate", "codec", "other", "language", "torrent", "wrong release", "camera", "same file", "adaptive"]) {
    const first = row("one", "1080p WEB-DL 2 GB");
    const lower = row("two", reason === "unknown" ? "WEB-DL" : reason === "larger" ? "720p 4 GB" :
      reason === "codec" ? "720p HEVC" : reason === "camera" ? "720p CAM" : "720p WEB-DL 1 GB");
    if (reason === "language") lower.description = "Spanish";
    if (reason === "torrent") { lower.infoHash = "a".repeat(40); delete lower.url; }
    if (reason === "wrong release") lower.behaviorHints = { bingeGroup: "another" };
    if (reason === "same file") {
      for (const source of [first, lower]) Object.assign(source, { infoHash: "a".repeat(40), fileIdx: 1, name: source.name + " cached" });
    }
    if (reason === "adaptive") lower.url += ".m3u8?variant=auto";
    const groups = reason === "other" ? [addon("a", first), addon("b", lower)] :
      [addon("a", first, lower, ...(reason === "duplicate" ? [{ ...lower }] : []))];
    const f = fixture(() => groups);
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    const start = f.played[0];
    assert.equal(start.options.continuity.reviewLower(start.url, 1080), null, reason);
    closeDetail();
  }
});

test("stall choices exclude contradictory cache claims and browser-incompatible audio aliases", async () => {
  const positives = ["⚡ [RD+]", "[RD+] H.264 AAC"];
  const negatives = ["⚡ [RD U]", "[RD+] unavailable", "⚡ Downloading", "[RD+] not available", "[RD+] 🎟",
    "[RD+] H.264 AC-3", "[RD+] DD+ 5.1", "[RD+] DDP5.1", "[RD+] DD5.1", "[RD+] E-AC-3"];
  const seen = [];
  for (const name of [...positives, ...negatives]) {
    const first = row("one", "[RD+] 1080p WEB-DL 2 GB");
    const lower = row("two", name, { title: "720p WEB-DL 1 GB" });
    const f = fixture(() => [addon("a", first, lower)]);
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    const start = f.played[0];
    if (start.options.continuity.reviewLower(start.url, 1080)) seen.push(name);
    closeDetail();
  }
  assert.deepEqual(seen, positives);
});

test("TV remote mode retains ordinary recovery without a keyboard-only offer", async () => {
  const first = row("one", "1080p WEB-DL 4 GB");
  const lower = row("two", "720p WEB-DL 2 GB");
  const f = fixture(() => [addon("a", first, lower)]);
  document.documentElement.classList.add("tv");
  try {
    await watchEpisode(newHost(), 1);
    assert.equal(f.played[0].options.continuity.reviewLower, undefined);
  } finally { document.documentElement.classList.remove("tv"); closeDetail(); }
});

test("Detail vetoes animation upscaling from original range evidence without changing badges", async () => {
  for (const [label, extra, allowed] of [
    ["A 720p WEB-DL", {}, true], ["A 720p HLG WEB-DL", {}, false],
    ["A 720p WEB-DL", { title: "Hybrid Log-Gamma" }, false],
    ["A 720p WEB-DL", { description: "HDR10+" }, false],
    ["A 720p WEB-DL", { behaviorHints: { filename: "Harbour.S01E01.HLG10.mkv" } }, false],
  ]) {
    const f = fixture(id => [addon("a", row(id, label, { url: "https://media.invalid/episode.m3u8", ...extra }))]);
    try {
      await watchEpisode(newHost(), 1);
      const { url, options } = f.played[0];
      assert.equal(options.animationEligible(url), allowed, label);
      assert.equal(options.animationEligible("https://media.invalid/unknown.m3u8"), false);
      if (label.includes("HLG")) assert.ok(!options.sourcePresentation(url).pills.includes("HLG"));
    } finally { closeDetail(); }
  }
});

test("direct and HLS playback start before subtitle discovery, with one listing shared across mirrors", async t => {
  t.after(closeDetail);
  for (const extension of ["mp4", "m3u8"]) {
    const file = id => ({ ...proved(id, "1080p English cached"), infoHash: "a".repeat(40), fileIdx: 2,
      url: `https://media.invalid/${id}.${extension}` });
    const f = fixture(() => [addon("a", file("first"), file("mirror"))]);
    const events = [], pending = deferred();
    f.onPlay = () => events.push("play");
    f.subtitles = (_addons, type, id) => { events.push([type, id]); return pending.promise; };
    await openDetail(newHost(), [], "series", series.id);
    await action("open-episode", { videoId: "tt7:1:1" });
    const started = action("play-best");
    assert.deepEqual(events, ["play"], "the click enters the media sink first");
    await started;
    assert.deepEqual(events, ["play", ["series", "tt7:1:1"]]);
    const { options } = f.played[0];
    assert.equal(options.fallbacks.length, 2);
    const tracks = [{ id: "one", lang: "en", url: "https://subs.invalid/one.vtt" }];
    pending.resolve(tracks);
    for (const _url of options.fallbacks) assert.equal(await options.subtitles, tracks);
    assert.equal(events.length, 2);
    closeDetail();
  }
});

test("a retired play settles its subtitle listing without sending the episode to an add-on", async t => {
  t.after(closeDetail);
  for (const change of ["account", "title", "close", "replacement", "nested play"]) {
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
    const requests = [];
    f.subtitles = (_addons, _type, id) => { requests.push(id); return []; };
    await openDetail(newHost(), [], "series", series.id);
    await action("open-episode", { videoId: "tt7:1:1" });
    if (change === "account") f.onPlay = () => f.account++;
    if (change === "title") f.onPlay = closeDetail;
    if (change === "nested play") f.onPlay = () => f.token++;
    const started = action("play-best");
    if (change === "close") closePlayer();
    if (change === "replacement") f.token++;
    await started;
    assert.deepEqual(await f.played[0].options.subtitles, []);
    assert.deepEqual(requests, [], change);
    closeDetail();
  }
});

test("subtitle discovery rechecks the installed providers after the movie starts", async t => {
  const transportUrl = "https://provider.invalid/manifest.json";
  const installed = { transportUrl, manifest: { name: "Fixture", id: "fixture", resources: ["stream", "subtitles"] } };
  const f = fixture(id => [addon(transportUrl, row(id, "Film 1080p"))]);
  f.meta = async id => ({ type: "movie", name: "Film", id });
  f.installed = [transportUrl];
  localStorage.setItem("vortx.web.addons.v1", JSON.stringify(f.installed));
  t.after(() => { closeDetail(); localStorage.removeItem("vortx.web.addons.v1"); });
  const requests = [];
  f.subtitles = (providers, type, id) => { requests.push([providers, type, id]); return []; };
  await openDetail(newHost(), [installed], "movie", "tt8"); await flush();
  await action("play-best");
  assert.deepEqual(requests, [[[installed], "movie", "tt8"]]);
  const started = action("play-best");
  f.installed = [];
  await started;
  assert.equal(f.played.length, 2);
  assert.deepEqual(await f.played[1].options.subtitles, []);
  assert.equal(requests.length, 1);
});

test("declining online timings or changing viewer synchronously inside Play prevents a lookup", async t => {
  t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
  for (const change of ["disabled", "owner", "permission"]) {
    globalThis.detailSettings = { onlineSkipSuggestions: change !== "disabled" };
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
    if (change === "owner") f.onPlay = () => f.account++;
    if (change === "permission") f.onPlay = () => { globalThis.detailSettings.onlineSkipSuggestions = false; };
    await watchEpisode(newHost(), 1);
    assert.equal(f.played.length, 1);
    assert.deepEqual(f.skipRequests, []);
    if (change === "disabled") assert.equal(f.played[0].options.skipTimingPending, false);
    if (change === "permission") assert.equal(f.skipDeliveries, 1, "empty timings release pending chapter protection");
    closeDetail();
  }
});

test("timings belong to the mounted episode and cannot follow a changed viewer", async t => {
  globalThis.detailSettings = { onlineSkipSuggestions: true };
  t.after(() => { globalThis.detailSettings = {}; });
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  f.pendingTiming = deferred();
  await watchEpisode(newHost(), 1);
  assert.deepEqual(f.skipRequests, [["tt7", 1, 1]]);
  f.account++;
  f.pendingTiming.resolve([]);
  await flush();
  assert.equal(f.skipDeliveries, 0);
  closeDetail();
});

test("partial episode coordinates cannot borrow a film or a neighbouring episode timing", async t => {
  globalThis.detailSettings = { onlineSkipSuggestions: true };
  t.after(() => { globalThis.detailSettings = {}; });
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  f.meta = async () => ({ ...series, videos: [{ ...series.videos[0], episode: undefined }] });
  await watchEpisode(newHost(), 1);
  assert.equal(f.played.length, 1);
  assert.deepEqual(f.skipRequests, []);
  closeDetail();
});

test("a short-lived signed opening is refreshed before EOF even when the listing is still fresh", async t => {
  const next = "tt7:1:2";
  const now = Date.now();
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL", id === next
    ? { url: "https://media.invalid/episode.mp4?exp=" + (now + (f.refreshes.length ? 60_000 : 1_000)) } : {}))]);
  try {
    t.mock.method(Date, "now", () => now);
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    const start = f.played[0].options;
    const old = await start.onPreloadNextEpisode();
    assert.ok(old?.retained());
    Date.now.mock.mockImplementation(() => now + 1_001);
    assert.equal(old.current(), false, "expired media is never adopted");
    assert.equal(old.retained(), false);
    const fresh = await start.onPreloadNextEpisode();
    assert.ok(fresh?.current());
    assert.notEqual(fresh.url, old.url);
    assert.deepEqual(f.refreshes, [next]);
    start.onNextEpisode();
    assert.equal(f.played[1].options.preloadedRow, fresh.row);
    assert.equal(f.calls(next), 2);
  } finally { closeDetail(); }
});

test("an unrelated expired link or a live matching alternative never causes an extra provider request", async () => {
  for (const mode of ["other installation", "other release", "live alternative"]) {
    const next = "tt7:1:2";
    const stale = row(next, "A 1080p WEB-DL", { url: "https://media.invalid/stale.mp4?exp=1" });
    if (mode === "other release") stale.behaviorHints.bingeGroup = "other";
    const live = row(next, "A 1080p WEB-DL");
    const f = fixture(id => id !== next ? [addon("a", row(id, "A 1080p WEB-DL"))] :
      [mode === "live alternative" ? addon("a", stale, live) : addon(mode === "other installation" ? "b" : "a", stale)]);
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 1920, 1080);
      const start = f.played[0].options;
      start.onPrepareNextEpisode();
      await flush();
      const offer = await start.onPreloadNextEpisode();
      assert.equal(offer?.url, mode === "live alternative" ? live.url : undefined, mode);
      assert.equal(f.calls(next), 1, mode);
    } finally { closeDetail(); }
  }
});

test("a long pause retires the old video offer as soon as its source lookup expires", async t => {
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const now = Date.now();
  try {
    t.mock.method(Date, "now", () => now);
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    const start = f.played[0].options;
    const old = await start.onPreloadNextEpisode();
    assert.ok(old?.retained());
    Date.now.mock.mockImplementation(() => now + 30 * 60_000);
    assert.equal(old.retained(), false);
    const fresh = await start.onPreloadNextEpisode();
    assert.ok(fresh?.current());
    assert.equal(f.calls("tt7:1:2"), 2);
    assert.equal(old.current(), false);
    start.onNextEpisode();
    assert.equal(f.played[1].options.preloadedRow, fresh.row);
  } finally { closeDetail(); }
});

test("the six-minute request returns the very same trusted next source that play adopts", async () => {
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  await watchEpisode(newHost(), 1);
  const start = f.played[0].options;
  assert.equal(await start.onPreloadNextEpisode(), null, "a listing or tap alone cannot start a load");
  firstFrame(f, 0, 1920, 1080);
  start.onPrepareNextEpisode();
  const candidate = await start.onPreloadNextEpisode();
  assert.ok(candidate);
  assert.equal(candidate.episodeId, "tt7:1:2");
  assert.equal(candidate.current(), true);
  assert.equal(f.calls("tt7:1:2"), 1);
  assert.equal(f.played.length, 1);
  let takeable = false;
  f.beforePlay = () => { takeable = candidate.current() && candidate.retained(); };
  start.onNextEpisode();
  assert.equal(takeable, true, "the player takes the opening just before the outgoing play token changes");
  assert.equal(f.played[1].url, candidate.url);
  assert.equal(f.played[1].options.preloadedRow, candidate.row);
  assert.equal(candidate.current(), false, "the old play no longer owns a lookup");
});

test("a different installation, release, filtered language, lower picture or protected row cannot open a video early", async t => {
  globalThis.detailSettings = { preferredAudioOnly:true };
  t.after(() => { globalThis.detailSettings = {}; });
  for (const candidate of [
    addon("b", row("two", "A 1080p WEB-DL")),
    addon("a", row("two", "A 720p WEB-DL")),
    addon("a", row("two", "A 1080p WEB-DL", { behaviorHints: { bingeGroup: "other" } })),
    addon("a", row("two", "A 1080p WEB-DL", { description: "French" })),
    addon("a", row("two", "A 1080p WEB-DL", { drm: "widevine" })),
    addon("a", row("two", "A 1080p WEB-DL", { behaviorHints: { bingeGroup: "edition", notWebReady: true } })),
    addon("a", row("two", "A 1080p WEB-DL", { externalUrl: "https://site.invalid/" })),
  ]) {
    const f = fixture(id => id.endsWith(":1") ? [addon("a", row(id, "A 1080p WEB-DL"))] : [candidate]);
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    assert.equal(await f.played[0].options.onPreloadNextEpisode(), null, JSON.stringify(candidate));
    assert.equal(f.played.length, 1);
    closeDetail();
  }
});

test("a waiting video cannot outlive the account, original choice or a late change in the decoded picture", async () => {
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  await watchEpisode(newHost(), 1);
  const start = f.played[0].options;
  firstFrame(f, 0, 1920, 1080);
  const candidate = await start.onPreloadNextEpisode();
  assert.ok(candidate?.current());
  start.continuity.measured(3840, 2160);
  assert.equal(candidate.retained(), false);
  assert.equal(candidate.current(), false);
  assert.equal(await start.onPreloadNextEpisode(), null);
  f.account = "different";
  assert.equal(candidate.current(), false);
});

const newsBase = "https://news.invalid/manifest.json";
const otherBase = "https://other.invalid/manifest.json";
function newsFile(id, route, changes = {}) {
  const filename = "Harbour.S01E0" + id.at(-1) + ".1080p.English.mp4";
  return {
    url: "https://media.invalid/" + route, name: "Usenet 1080p English",
    behaviorHints: { filename, bingeGroup: "original", videoSize: 1_234_567_890, videoHash: "abcdef012345678" + id.at(-1) },
    ...changes,
  };
}
async function openNews(t, list, installed = [newsBase, otherBase]) {
  const f = fixture(list);
  f.installed = installed;
  localStorage.setItem("vortx.web.addons.v1", JSON.stringify(f.installed));
  t.after(() => { closeDetail(); localStorage.removeItem("vortx.web.addons.v1"); });
  const read = f.fetchStreams;
  f.providers = [];
  f.fetchStreams = (id, listing, providers) => {
    if (listing.refind) f.providers.push(providers.map(row => row.transportUrl));
    return read(id, listing);
  };
  await openDetail(newHost(), f.installed.map((transportUrl, i) => ({
    transportUrl, manifest: { id: "news" + i, name: "News", resources: ["stream"] },
  })), "series", series.id);
  await action("open-episode", { videoId: "tt7:1:1" }); await flush();
  await action("play-best");
  return f;
}
const retryNews = (options, floor = 1080, signal = new AbortController().signal) =>
  options.usenetRecovery.next(floor, signal, () => true);

test("direct Usenet retries only this installed release and file, then re-finds its signed link once", async t => {
  const id = "tt7:1:1", original = newsFile(id, "edge-a?token=old");
  const mirror = newsFile(id, "edge-b"), fresh = newsFile(id, "edge-a?token=new");
  const badHint = fields => newsFile(id, "bad", { behaviorHints: { ...original.behaviorHints, ...fields } });
  let reads = 0;
  const f = await openNews(t, () => ++reads === 1 ? [
    addon(newsBase, original, newsFile(id, "edge-a?token=alias"), badHint({ filename: "Harbour.S01E02.1080p.English.mp4" }),
      badHint({ videoSize: 1 }), badHint({ videoHash: "aaaabbbbccccdddd" }), badHint({ bingeGroup: "different" }),
      newsFile(id, "different", { name: "Direct 1080p English" }), newsFile(id, "edge-b", { drm: true }),
      newsFile(id, "item.nzb"), newsFile(id, "list.m3u8"), newsFile(id, "extra", { nzbUrl: "https://index.invalid/item" }),
      newsFile(id, "S01E02/other"), newsFile(id, "foreign", { name: "Usenet 1080p Hindi" }),
      newsFile(id, "low", { name: "Usenet 720p English" }), newsFile(id, "queued", { name: "Usenet uncached" }),
      newsFile(id, "torrent", { url: undefined, infoHash: "a".repeat(40) }), mirror, { ...mirror }),
    addon(otherBase, newsFile(id, "other-edge")),
  ] : [addon(newsBase, original, mirror, fresh)]);
  const { url, options } = f.played[0];
  assert.equal(url, original.url);
  assert.ok(options.usenetRecovery);
  assert.equal(await retryNews(options), mirror.url);
  assert.deepEqual(f.refreshes, [], "no provider read while a safe mirror remains");
  assert.equal(await retryNews(options), fresh.url);
  assert.equal(options.sourceFacts.get(fresh.url).resolution, 1080);
  assert.equal(await retryNews(options), null);
  assert.deepEqual(f.refreshes, [id]);
  assert.deepEqual(f.providers, [[newsBase]]);
  assert.equal(f.played.length, 1, "recovery chooses a URL without opening it");
});

test("prepared Usenet Next lists early without opening media and can repair only the admitted episode", async t => {
  const next = "tt7:1:2";
  let reads = 0;
  const f = await openNews(t, id => [addon(newsBase, newsFile(id, id === next && ++reads > 1 ? "renewed" : id))]);
  firstFrame(f, 0, 1920, 1080);
  const options = f.played[0].options;
  assert.equal(await options.onPreloadNextEpisode(), null);
  assert.equal(f.calls(next), 1);
  assert.deepEqual(f.refreshes, []);
  options.onNextEpisode(); await flush();
  assert.equal(f.played.length, 2);
  const incoming = f.played[1].options;
  assert.equal(incoming.item.resumeId, next);
  assert.equal(incoming.continuity.minimumHeight, 1080);
  assert.equal(await retryNews(incoming), newsFile(next, "renewed").url);
  assert.deepEqual(f.refreshes, [next]);
  assert.deepEqual(f.providers, [[newsBase]]);
});

test("a Next miss that already re-found the listing gets no second refresh on media failure", async t => {
  const next = "tt7:1:2";
  let reads = 0;
  const f = await openNews(t, id => [addon(newsBase, ...(id === next && ++reads === 1 ? [] : [newsFile(id, id)]))]);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush(); await flush();
  assert.deepEqual(f.refreshes, [next]);
  assert.equal(await retryNews(f.played[1].options), null);
  assert.deepEqual(f.refreshes, [next]);
});

test("direct Usenet recovery is bounded and considers decoded height even before the next frame", async t => {
  const f = await openNews(t, id => [addon(newsBase, ...Array.from({ length: 10 }, (_, i) => newsFile(id, "file-" + i)))]);
  const options = f.played[0].options;
  for (let i = 1; i <= 3; i++) assert.equal(await retryNews(options), "https://media.invalid/file-" + i);
  assert.equal(await retryNews(options), null);
  assert.deepEqual(f.refreshes, []);
  await action("play-best");
  assert.equal(await retryNews(f.played[1].options, 2160), null);
  assert.deepEqual(f.refreshes, ["tt7:1:1"]);
});

test("a deferred Usenet response cannot outlive the exact selection, installation, profile or permission", async t => {
  for (const retire of ["selection", "provider", "account", "setting", "abort", "close", "file"]) {
    const reply = deferred();
    let reads = 0;
    const selected = newsFile("tt7:1:1", "expired");
    const f = await openNews(t, id => id.endsWith(":2") ? [] : ++reads === 1 ? [addon(newsBase, selected)] : reply.promise);
    const controller = new AbortController();
    const pending = retryNews(f.played[0].options, 1080, controller.signal);
    assert.equal(reads, 2);
    if (retire === "selection") await action("open-episode", { videoId: "tt7:1:2" });
    if (retire === "provider") f.installed = [];
    if (retire === "account") f.account++;
    if (retire === "setting") f.checksRetired = true;
    if (retire === "abort") controller.abort();
    if (retire === "close") closePlayer();
    if (retire === "file") selected.behaviorHints.filename = "Another.mp4";
    reply.resolve([addon(newsBase, newsFile("tt7:1:1", "replacement"))]);
    assert.equal(await pending, null, retire);
    closeDetail(); await flush();
  }
});

test("Usenet never changes a file selector, even if the listing repeats the same strong file hints", async t => {
  const id = "tt7:1:1", selected = newsFile(id, "media?file=2&token=old");
  const fresh = newsFile(id, "media?token=new&file=2");
  let reads = 0;
  const f = await openNews(t, () => [addon(newsBase, ...(++reads === 1 ? [
    selected, newsFile(id, "media?token=old&file=2"), newsFile(id, "media?file=3&token=another"),
  ] : [selected, fresh]))]);
  assert.equal(await retryNews(f.played[0].options), fresh.url);
  assert.deepEqual(f.refreshes, [id]);
});

test("filename-only Usenet can renew a signed route but cannot try a different file or route", async t => {
  const id = "tt7:1:1";
  const file = route => newsFile(id, route, { behaviorHints: { filename: "Harbour.S01E01.1080p.mp4", bingeGroup: "original" } });
  const first = file("original?token=old");
  let reads = 0;
  const f = await openNews(t, () => [addon(newsBase, ...(++reads === 1 ? [first, file("other")] :
    [first, file("other"), file("original?token=new")]))]);
  assert.equal(await retryNews(f.played[0].options), file("original?token=new").url);
  assert.deepEqual(f.refreshes, [id]);
});

test("an add-on's newspaper marker never triggers a speculative media load", async t => {
  const f = await openNews(t, id => [addon(newsBase, newsFile(id, id, { name: "📰 1080p English" }))]);
  firstFrame(f, 0, 1920, 1080);
  assert.equal(await f.played[0].options.onPreloadNextEpisode(), null);
  assert.equal(f.calls("tt7:1:2"), 1);
});

test("changing an episode ID in place cannot retarget a pending Usenet recovery", async t => {
  const pending = deferred();
  let reads = 0;
  const f = await openNews(t, id => ++reads === 1 ? [addon(newsBase, newsFile(id, id))] : pending.promise);
  const options = f.played[0].options;
  const retry = retryNews(options);
  const episode = options.browse.episode;
  const original = episode.id;
  try {
    episode.id = "new-id";
    pending.resolve([addon(newsBase, newsFile(original, "renewed"))]);
    assert.equal(await retry, null);
  } finally { episode.id = original; }
});

test("a repaired Next episode cannot reopen the previous episode's URL under new labels", async t => {
  const next = "tt7:1:2";
  // Different episodes carry distinct file hashes. A reused old hash and
  // the old route are independently ineligible, even with new metadata.
  const second = route => {
    const row = newsFile(next, route);
    row.behaviorHints.videoHash = "abcdef012345678a";
    return row;
  };
  const oldHash = newsFile(next, "old-hash");
  oldHash.behaviorHints.videoHash = newsFile("tt7:1:1", "one").behaviorHints.videoHash;
  const f = await openNews(t, id => [addon(newsBase, ...(id === next ?
    [oldHash, second("two"), second("one"), second("two-mirror")] : [newsFile(id, "one")]))]);
  firstFrame(f, 0, 1920, 1080);
  f.played[0].options.onNextEpisode(); await flush();
  assert.equal(f.played[1].url, newsFile(next, "two").url);
  assert.equal(await retryNews(f.played[1].options), newsFile(next, "two-mirror").url);
  assert.deepEqual(f.refreshes, []);
});

test("TV movie playback can recover a direct Usenet file without opting in to a lower picture", async t => {
  document.documentElement.classList.add("tv");
  t.after(() => { document.documentElement.classList.remove("tv"); closeDetail(); });
  const file = route => newsFile("film", route, {
    behaviorHints: { filename: "Harbour.2026.1080p.English.mp4", bingeGroup: "original", videoSize: 1_234_567_890 },
  });
  const f = fixture(() => [addon(newsBase, file("film"), file("film-mirror"))]);
  f.meta = async id => ({ type: "movie", name: "Harbour", id });
  await openDetail(newHost(), [], "movie", "tt9"); await flush();
  await action("play-best");
  const options = f.played[0].options;
  assert.equal(options.continuity.reviewLower, undefined);
  assert.equal(await retryNews(options), file("film-mirror").url);
  assert.deepEqual(f.refreshes, []);
});

const choice = (host, name, suffix = "") => host.querySelector('[data-action="' + name + '"]' + suffix);
async function pressChoice(host, name, suffix) {
  const button = choice(host, name, suffix);
  assert.ok(button, name + (suffix ?? ""));
  button.focus();
  await handleDetailClick(button);
  return button;
}
const kindOf = (number, kind) => '[data-video-id="tt7:1:' + number + '"][data-kind="' + kind + '"]';
const cardsOf = host => host.querySelectorAll(".episode").map(card => card.dataset.videoId);
const clearEpisodeChoices = () => {
  closeDetail();
  for (const key of localStorage.values.keys()) if (key.startsWith("vortx.web.episode-choices.")) localStorage.removeItem(key);
  dom.document.documentElement.classList.remove("tv");
};

test("whole episodes are labelled only by explicit choice, reversible, searchable and manually reachable on TV", async t => {
  t.after(clearEpisodeChoices);
  dom.document.documentElement.classList.add("tv");
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  f.meta = async () => ({ ...series, videos: series.videos.map(v => ({ ...v, title: "Recap filler", filler: true })) });
  const host = newHost();
  await openDetail(host, [], "series", series.id); await flush();
  assert.deepEqual(cardsOf(host), series.videos.map(v => v.id));
  assert.equal(host.querySelector(".episode-kind"), null);
  await pressChoice(host, "episode-options");
  const second = kindOf(2, "recap"), third = kindOf(3, "filler");
  await pressChoice(host, "mark-episode", second);
  assert.equal(document.activeElement, choice(host, "mark-episode", second));
  assert.equal(document.activeElement.getAttribute("aria-pressed"), "true");
  await pressChoice(host, "mark-episode", third);
  await pressChoice(host, "hide-recaps");
  await pressChoice(host, "skip-fillers");
  assert.equal(choice(host, "skip-recaps").getAttribute("aria-pressed"), "false");
  assert.equal(choice(host, "hide-fillers").getAttribute("aria-pressed"), "false");
  await pressChoice(host, "episode-options");
  assert.deepEqual(cardsOf(host), ["tt7:1:1", "tt7:1:3"]);
  assert.equal(host.querySelector(".episode-kind").textContent, "Filler");
  await pressChoice(host, "show-all-episodes");
  assert.deepEqual(cardsOf(host), series.videos.map(v => v.id));
  assert.equal(f.played.length, 0);
  assert.equal(f.calls("tt7:1:2"), 0);
  await pressChoice(host, "episode-options");
  await pressChoice(host, "mark-episode", second);
  assert.equal(choice(host, "mark-episode", second).getAttribute("aria-pressed"), "false");
  await pressChoice(host, "episode-options");
  assert.deepEqual(cardsOf(host), series.videos.map(v => v.id));
  await action("open-episode", { videoId: "tt7:1:3" }); await flush();
  await action("play-best");
  assert.equal(f.played[0].options.item.resumeId, "tt7:1:3");
});

async function markedSeries(t, episodes = [2]) {
  t.after(clearEpisodeChoices);
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  await openDetail(host, [], "series", series.id); await flush();
  await pressChoice(host, "episode-options");
  for (const n of episodes) await pressChoice(host, "mark-episode", kindOf(n, "recap"));
  await pressChoice(host, "skip-recaps");
  await pressChoice(host, "episode-options");
  return { host, f };
}

test("whole episode Next prepares, preloads and plays only the first retained episode, leaving the drawer intact", async t => {
  const { host, f } = await markedSeries(t);
  await watchEpisode(host, 1); firstFrame(f, 0, 1920, 1080);
  const start = f.played[0].options;
  assert.deepEqual(start.browse.episodes().map(v => v.id), series.videos.map(v => v.id));
  start.onPrepareNextEpisode(); await flush();
  const offered = await start.onPreloadNextEpisode();
  assert.equal(offered?.episodeId, "tt7:1:3");
  assert.ok(offered.current());
  start.onNextEpisode(); await flush();
  assert.equal(f.calls("tt7:1:2"), 0);
  assert.equal(f.calls("tt7:1:3"), 1);
  assert.deepEqual(f.played.map(p => p.options.item.resumeId), ["tt7:1:1", "tt7:1:3"]);
  assert.equal(f.played[1].options.onNextEpisode, undefined);
});

test("a retained label cannot skip over conflicting episode or release data", async t => {
  const { host, f } = await markedSeries(t);
  const [one, two, three] = series.videos;
  for (const fields of [{ seriesId: "tt8" }, { videoId: "tt7:2:2" }, { type: "movie" }, { isScheduled: true },
    { behaviorHints: { scheduled: true } }, { isSpecial: true }, { isReleased: false }]) {
    f.meta = async () => ({ ...series, videos: [one, { ...two, ...fields }, three] });
    const at = f.played.length;
    const before = f.calls(three.id);
    await watchEpisode(host, 1);
    firstFrame(f, at, 1920, 1080);
    const start = f.played[at].options;
    start.onPrepareNextEpisode?.(); await flush();
    start.onNextEpisode?.(); await flush();
    assert.equal(f.calls(three.id), before);
    assert.notEqual(f.played[at + 1]?.options.item.resumeId, three.id);
    closePlayer();
    closeDetail();
  }
});

test("whole episode Next stops at a skipped finale without preparing or wrapping", async t => {
  const { host, f } = await markedSeries(t, [2, 3]);
  await watchEpisode(host, 1);
  const start = f.played[0].options;
  for (const name of ["onPrepareNextEpisode", "onPreloadNextEpisode", "onNextEpisode"]) assert.equal(start[name], undefined);
  assert.equal(f.calls("tt7:1:2") + f.calls("tt7:1:3"), 0);
  start.browse.play(start.browse.episodes()[1]); await flush();
  assert.equal(f.calls("tt7:1:2"), 1, "manual selection can still reach an omitted episode");
});

for (const [changed, expected] of [["same", 3], ["include", 2], ["malformed", null]]) {
  test(`a new Watch reads the current local episode order when the grid snapshot expired (${changed})`, async t => {
    const { host, f } = await markedSeries(t);
    await action("open-episode", { videoId: "tt7:1:1" }); await flush();
    const [key, raw] = [...localStorage.values].find(([key]) => key.startsWith("vortx.web.episode-choices."));
    const rules = JSON.parse(raw);
    if (changed === "include") rules.recap.skip = false;
    localStorage.setItem(key, changed === "malformed" ? "invalid" : JSON.stringify(rules, null, 1));
    await action("play-best"); firstFrame(f, 0, 1920, 1080);
    const options = f.played[0].options;
    assert.equal(options.nextAfterFinish?.() ?? null, expected ? `tt7:1:${expected}` : null);
    options.onNextEpisode(); await flush();
    assert.deepEqual(f.played.map(p => p.options.item.resumeId),
      expected ? ["tt7:1:1", `tt7:1:${expected}`] : ["tt7:1:1"]);
    if (expected !== 2) assert.equal(f.calls("tt7:1:2"), 0);
  });
}

test("whole episode choices expire before a prepared advance after a storage change", async t => {
  const { host, f } = await markedSeries(t);
  await watchEpisode(host, 1); firstFrame(f, 0, 1920, 1080);
  const start = f.played[0].options;
  const offered = await start.onPreloadNextEpisode();
  assert.equal(offered?.episodeId, "tt7:1:3");
  const [key, raw] = [...localStorage.values].find(([key]) => key.startsWith("vortx.web.episode-choices."));
  assert.doesNotMatch(key + raw, /tt7|Harbour|Episode 2|https:/);
  localStorage.removeItem(key);
  assert.equal(offered.current(), false);
  assert.equal(offered.retained(), false);
  start.onNextEpisode(); await flush();
  assert.equal(f.played.length, 1);
  assert.equal(f.calls("tt7:1:2"), 0);
});

test("whole episode choices never cross a changed ID, future date, live entry, gap or incomplete sequence", async t => {
  const { host, f } = await markedSeries(t);
  const [one, two, three] = series.videos;
  for (const [videos, expected] of [
    [[one, { ...two, id: "other-cut" }, three], "other-cut"],
    [[one, { ...two, released: "9999-01-01" }, three], null],
    [[one, { ...two, isLive: true }, three], null],
    [[one, two, { ...three, id: "tt7:1:4", episode: 4 }], null],
    [[one, two, three, { ...three, id: "duplicate" }], null],
  ]) {
    f.meta = async () => ({ ...series, videos });
    await watchEpisode(host, 1); const at = f.played.length - 1; firstFrame(f, at, 1920, 1080);
    const start = f.played[at].options;
    start.onPrepareNextEpisode?.(); await flush();
    start.onNextEpisode?.(); await flush();
    assert.equal(f.played.length, at + (expected ? 2 : 1), JSON.stringify(videos));
    if (expected) assert.equal(f.played.at(-1).options.item.resumeId, expected);
    assert.equal(f.calls(three.id), 0);
    closePlayer(); closeDetail();
  }
});

test("whole episode editing excludes specials, ambiguous IDs, live, unaired, spoofed rows and retired owners", async t => {
  t.after(clearEpisodeChoices);
  const f = fixture(() => []);
  const host = newHost();
  const videos = [series.videos[0], { ...series.videos[1], released: "2024-02-31" }, { ...series.videos[2], live: true },
    { id: "tt7:0:1", season: 0, episode: 1 }, { id: "tt7:9", season: 1, episode: 4 }];
  f.meta = async () => ({ ...series, videos });
  await openDetail(host, [], "series", series.id); await flush();
  await pressChoice(host, "episode-options");
  assert.equal(host.querySelectorAll('[data-action="mark-episode"]').length, 2);
  const stale = choice(host, "mark-episode", kindOf(1, "recap"));
  await action("mark-episode", { videoId: "tt7:1:1", kind: "recap" });
  assert.equal(stale.getAttribute("aria-pressed"), "false");
  f.account++;
  await handleDetailClick(stale);
  assert.ok(![...localStorage.values.keys()].some(key => key.startsWith("vortx.web.episode-choices.")));
});

test("whole episode omission cannot start at an ambiguous, live or unaired origin", async t => {
  const { host, f } = await markedSeries(t);
  for (const patch of [{ id: "tt7:9" }, { id: "tt8:1" }, { released: "9999-01-01" }, { live: true }]) {
    const origin = { ...series.videos[0], ...patch };
    f.meta = async () => ({ ...series, videos: [origin, ...series.videos.slice(1)] });
    await openDetail(host, [], "series", series.id);
    await action("open-episode", { videoId: origin.id }); await flush();
    await action("play-best");
    const at = f.played.length - 1;
    firstFrame(f, at, 1920, 1080);
    const options = f.played[at].options;
    options.onPrepareNextEpisode?.(); await flush();
    options.onNextEpisode?.(); await flush();
    assert.equal(f.calls("tt7:1:2") + f.calls("tt7:1:3"), 0, JSON.stringify(patch));
    assert.equal(f.played.length, at + 1);
    closePlayer(); closeDetail();
  }
});

test("whole episode policy withdrawal cancels a pending advance without starting a second lookup", async t => {
  const { host, f } = await markedSeries(t);
  const pending = deferred();
  let attempts = 0;
  const read = f.fetchStreams;
  f.fetchStreams = (id, ...args) => {
    if (id !== "tt7:1:3") return read(id, ...args);
    attempts++;
    return pending.promise;
  };
  await watchEpisode(host, 1); firstFrame(f, 0, 1920, 1080);
  const options = f.played[0].options;
  options.onPrepareNextEpisode();
  options.onNextEpisode();
  const key = [...localStorage.values.keys()].find(key => key.startsWith("vortx.web.episode-choices."));
  localStorage.removeItem(key);
  pending.resolve([addon("a", row("third", "A 1080p WEB-DL"))]); await flush();
  assert.equal(attempts, 1);
  assert.equal(f.played.length, 1);
  assert.equal(f.calls("tt7:1:2"), 0);
  assert.equal(host.querySelector('[data-action="play-best"]'), null);
});

test("whole episode list filtering keeps search, chart jump and hidden season recovery aligned", async t => {
  const { host, f } = await markedSeries(t, [1,2,3]);
  await pressChoice(host, "episode-options");
  await pressChoice(host, "hide-recaps");
  await pressChoice(host, "episode-options");
  assert.deepEqual(cardsOf(host), []);
  assert.match(host.textContent, /3 hidden/);
  await pressChoice(host, "show-all-episodes");
  assert.equal(cardsOf(host).length, 3);
  await pressChoice(host, "show-all-episodes");
  await pressChoice(host, "season-chart");
  await pressChoice(host, "chart-jump", '[data-season="1"][data-episode="2"]');
  assert.equal(document.activeElement?.dataset.videoId, "tt7:1:2");
  assert.equal(f.played.length, 0);
  assert.ok(host.querySelector(".episode-query"));
});

test("whole episode filters retain a clearable query and Escape closes editing first when search is empty", async t => {
  const { host } = await markedSeries(t, [2, 3]);
  host.addEventListener("click", event => handleDetailClick(event.target));
  await pressChoice(host, "episode-options");
  await pressChoice(host, "hide-recaps");
  const field = host.querySelector(".episode-query");
  field.value = "#2";
  field.dispatchEvent(new FakeEvent("input"));
  await pressChoice(host, "episode-options");
  assert.equal(host.querySelector(".episode-query")?.value, "#2");
  assert.deepEqual(cardsOf(host), []);
  host.querySelector(".episode-clear").click();
  assert.deepEqual(cardsOf(host), ["tt7:1:1"]);
  await pressChoice(host, "episode-options");
  const key = keydown("Escape");
  choice(host, "mark-episode", kindOf(2, "recap")).dispatchEvent(key);
  assert.equal(key.defaultPrevented, true);
  assert.equal(choice(host, "episode-options").getAttribute("aria-expanded"), "false");
  assert.equal(document.activeElement, choice(host, "episode-options"));
});

test("whole episode write failure keeps the original choice and exposes a visible, spoken notice", async t => {
  t.after(clearEpisodeChoices);
  const host = newHost();
  fixture(() => []);
  await openDetail(host, [], "series", series.id); await flush();
  await pressChoice(host, "episode-options");
  try {
    localStorage.fault = (op, key) => {
      if (op === "before-set" && key.startsWith("vortx.web.episode-choices.")) throw Error("unavailable");
    };
    await pressChoice(host, "mark-episode", kindOf(2, "recap"));
    assert.equal(choice(host, "mark-episode", kindOf(2, "recap")).getAttribute("aria-pressed"), "false");
    assert.match(host.querySelector('.episodes-section [role="alert"]')?.textContent ?? "", /could not save/i);
  } finally { localStorage.fault = undefined; }
});

test("whole episode Next cannot prepare from a source marked as a scheduled programme", async t => {
  const { host, f } = await markedSeries(t);
  f.fetchStreams = async id => [addon("a", row(id, "A 1080p WEB-DL", { isLive: true }))];
  await watchEpisode(host, 1);
  const { options } = f.played[0];
  assert.equal(options.onNextEpisode, undefined);
  assert.equal(options.onPrepareNextEpisode, undefined);
  assert.equal(options.onPreloadNextEpisode, undefined);
});

test("after credits uses only already admitted Detail picks and opens a title under the original viewer", async t => {
  const { activeProfile } = await import("./profiles.ts");
  const { viewerLocal } = await import("./viewerLocal.ts");
  const owner = activeProfile();
  const key = viewerLocal("post-play").key;
  const oldLocation = globalThis.location;
  globalThis.location = { hash: "#/detail/movie/tt9" };
  const host = newHost();
  t.after(() => {
    closeDetail();
    host.remove();
    globalThis.location = oldLocation;
    localStorage.removeItem(key);
    delete owner.kids;
  });
  const start = async () => {
    const f = fixture(() => [addon("a", row("film", "1080p BluRay"))]);
    f.meta = async id => ({ id, type: "movie", name: "Harbour" });
    f.similar = [{ type: "movie", id: "tt9000999", name: "Fresh" }];
    await openDetail(host, [], "movie", "tt9"); await flush();
    await action("play-best");
    return [f, f.played[0]?.options.browse];
  };
  const initial = (await import("./postPlay.ts")).postPlaySetting(owner.id);
  assert.ok(initial.enabled);
  assert.ok(initial.toggle());
  const [, off] = await start();
  assert.equal(off.postPlay, undefined);
  assert.ok((await import("./postPlay.ts")).postPlaySetting(owner.id).toggle());
  const [f, browse] = await start();
  assert.deepEqual(browse.postPlay().map(row => row.item.id), ["tt9000999"]);
  assert.equal(f.calls("tt9"), 1);
  assert.equal(f.calls("tt9000999"), 0, "no source requests for post-play cards");
  assert.equal(f.played.length, 1);
  f.similarExpired = true;
  assert.deepEqual(browse.postPlay(), [], "retired provider pages never supply picks");
  f.similarExpired = false;
  f.account++;
  assert.deepEqual(browse.postPlay(), []);
  const [fresh, picks] = await start();
  picks.open(picks.postPlay()[0].item);
  assert.equal(globalThis.location.hash, "#/detail/movie/tt9000999");
  assert.equal(fresh.closed, 1);
  assert.equal(fresh.played.length, 1);
  owner.kids = true;
  assert.equal((await start())[1], undefined);
});

test("after credits validates the original complete episode inventory, exact prior plays and finale metadata", async t => {
  const { activeProfile } = await import("./profiles.ts");
  const { postPlaySetting } = await import("./postPlay.ts");
  const { id } = activeProfile();
  const host = newHost();
  assert.ok(postPlaySetting(id).permitted());
  t.after(() => { closeDetail(); host.remove(); });
  const locks = Object.getOwnPropertyDescriptor(navigator, "locks");
  Object.defineProperty(navigator, "locks", { value: { request: async (_, __, fn) => fn() }, configurable: true });
  const history = (await import("./store.ts")).openWatchHistory(id);
  t.after(async () => {
    const win = Object.getOwnPropertyDescriptor(globalThis, "window");
    if (!win) globalThis.window = new EventTarget();
    try {
      await history.clear();
    } finally {
      if (!win) delete globalThis.window;
      if (locks) Object.defineProperty(navigator, "locks", locks);
      else delete navigator.locks;
    }
  });
  for (const mode of ["jump", "legacy", "completed", "foreign", "partial", "missing", "returning", "later", "special"]) {
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
    const videos = series.videos.map(v => ({ ...v, released: "2020-01-01" }));
    if (mode === "foreign") videos[0].seriesId = "other";
    if (mode === "partial") videos.push({ id: "damaged" });
    if (mode === "later") videos.push({ id: "tt7:2:1", season: 2, episode: 1, released: "2999-01-01" });
    if (mode === "special") videos[2].season = 0;
    f.meta = async () => ({ ...series, videos, status: mode === "returning" ? "Returning Series" : "Ended",
      number_of_episodes: mode === "missing" ? undefined : 3 });
    f.finished = mode === "jump" ? [] : [videos[0].id, videos[1].id];
    // The shared browser's legacy Continue Watching tombstones survive an account reset.
    // Even after opting back in, only confirmed plays from this viewer establish a finale.
    if (mode === "completed") {
      await history.record(true);
      for (const videoId of f.finished) await history.complete({ type: "series", metaId: series.id, videoId,
        title: series.name, watchedAt: new Date(Date.now() - 60_000).toISOString(), watched: true,
        offsetMs: 0, durationMs: 100000, timesWatched: 1 }, () => true);
    }
    f.similar = [{ type: "series", id: "tt9000999", name: "Fresh" }];
    if (mode === "special") {
      videos[2].id = "tt7:0:3";
      await openDetail(host, [], "series", series.id);
      await action("open-episode", { videoId: videos[2].id }); await flush();
      await action("play-best");
    } else await watchEpisode(host, 3);
    const opts = f.played[0].options;
    const picks = opts.browse.postPlay?.() ?? [];
    assert.deepEqual(picks.map(row => row.item.id), mode === "completed" ? ["tt9000999"] : [], mode);
    closePlayer();
    closeDetail();
  }
});

test("series shuffle in the web player uses the retained release and keeps natural Next independent of display order", async t => {
  t.after(clearEpisodeChoices);
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  await openDetail(host, [], "series", series.id); await flush();
  host.querySelector('[data-episode-order="descending"]').click();
  await action("open-episode", { videoId: "tt7:1:1" }); await flush();
  await action("play-best");
  firstFrame(f, 0, 1920, 1080);
  const browser = f.played[0].options.browse;
  const choices = browser.shuffle.pool(1, true);
  assert.deepEqual(choices.map(v => v.id), ["tt7:1:2", "tt7:1:3"]);
  assert.equal(f.calls("tt7:1:2"), 0);
  browser.play(choices[0]);
  await flush();
  assert.equal(f.played[1].options.item.resumeId, "tt7:1:2");
  firstFrame(f, 1, 1920, 1080);
  f.played[1].options.onNextEpisode();
  await flush();
  assert.deepEqual(f.played.map(play => play.options.item.resumeId), ["tt7:1:1", "tt7:1:2", "tt7:1:3"]);
});

test("series shuffle cancels a private suggestion when the viewer opens the episode label editor", async t => {
  t.after(clearEpisodeChoices);
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  await openDetail(host, [], "series", series.id); await flush();
  const find = key => host.querySelector('[data-shuffle="' + key + '"]');
  find("toggle").click();
  find("private").click();
  const stale = find("open");
  await pressChoice(host, "episode-options");
  assert.equal(find("toggle"), null);
  stale.click();
  await pressChoice(host, "episode-options");
  assert.equal(find("toggle").getAttribute("aria-expanded"), "false");
  assert.equal(f.played.length, 0);
  for (const video of series.videos) assert.equal(f.calls(video.id), 0);
});

test("series shuffle retains raw provider exclusions in the player without reordering Next", async t => {
  t.after(clearEpisodeChoices);
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  f.meta = async () => ({ ...series, videos: [
    ...series.videos,
    { id: "foreign", season: 1, episode: 4, behaviorHints: { parentId: "another" } },
    { id: "trailer", season: 1, episode: 5, behaviorHints: { isTrailer: true } },
    { id: "part", season: 1, episode: 6, partNumber: 2 },
  ] });
  await watchEpisode(newHost(), 1);
  firstFrame(f, 0, 1920, 1080);
  const { browse, onNextEpisode } = f.played[0].options;
  assert.deepEqual(browse.shuffle.pool(null, false).map(v => v.id), ["tt7:1:2", "tt7:1:3"]);
  assert.equal(browse.episodes().length, 6, "manual chooser keeps the full listing");
  onNextEpisode(); await flush();
  assert.equal(f.played[1].options.item.resumeId, "tt7:1:2");
  for (const id of ["foreign", "trailer", "part"]) assert.equal(f.calls(id), 0);
});

for (const mode of ["warm", "pending", "cold", "empty"]) {
  test("Up next chooses sources without starting a verified match or repeating a " + mode + " listing", async () => {
    const next = "tt7:1:2";
    const f = fixture(id => mode === "empty" && id === next ? [] : [addon("a", row(id, "A 1080p WEB-DL"))]);
    f.meta = async () => ({ ...series, videos: series.videos.map((v, i) => i === 1 ? {
      ...v, title: "Unseen secret", overview: "The hidden arrival", thumbnail: "https://still.invalid/secret.jpg",
    } : v) });
    const host = newHost();
    try {
      await watchEpisode(host, 1);
      firstFrame(f, 0, 1920, 1080);
      const start = f.played[0].options;
      const prompt = start.upNext;
      assert.equal(prompt?.read()?.code, "S1E2");
      assert.doesNotMatch(JSON.stringify(prompt.read()), /secret|arrival|still\.invalid/);
      assert.equal(f.calls(next), 0, "drawing the prompt never looks for a source");
      if (mode === "pending" || mode === "warm") start.onPrepareNextEpisode();
      if (mode === "warm") await flush();
      prompt.choose();
      prompt.choose();
      await flush();
      assert.equal(f.played.length, 1);
      assert.equal(f.calls(next), 1);
      assert.equal(f.closed, 1);
      assert.equal(dom.document.activeElement?.dataset.action, mode === "empty" ? "refresh-sources" : "play-stream");
      assert.doesNotMatch(host.innerHTML, /Unseen secret|hidden arrival|still\.invalid|could not be verified/);
      assert.match(host.innerHTML, /S1\s*·?\s*E2/);
      if (mode !== "empty") {
        await handleDetailClick(dom.document.activeElement);
        assert.equal(f.played.length, 2);
        assert.equal(f.played[1].options.item.resumeId, next);
      }
    } finally { closeDetail(); }
  });
}

test("Up next does not disclose or open a stale destination, including an in-place identity change", async () => {
  for (const mode of ["account", "episode", "number", "selection", "retired"]) {
    const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
    try {
      await watchEpisode(newHost(), 1);
      const { upNext, browse } = f.played[0].options;
      const next = browse.episodes()[1];
      assert.equal(upNext?.read()?.code, "S1E2");
      if (mode === "account") f.account++;
      if (mode === "episode") next.id = "another";
      if (mode === "number") next.episode = 4;
      if (mode === "selection") closePlayer();
      if (mode === "retired") closeDetail();
      assert.equal(upNext.read(), null, mode);
      assert.equal(upNext.automatic(), false, mode);
      upNext.choose();
      await flush();
      assert.equal(f.calls("tt7:1:2") + f.calls("another"), 0, mode);
      assert.equal(f.played.length, 1, mode);
    } finally { closeDetail(); }
  }
});

test("Up next rejects a destination changed while its manual source list is outstanding", async () => {
  const pending = deferred();
  const f = fixture(id => id === "tt7:1:2" ? pending.promise : [addon("a", row(id, "A 1080p WEB-DL"))]);
  const host = newHost();
  try {
    await watchEpisode(host, 1);
    const { upNext, browse } = f.played[0].options;
    const next = browse.episodes()[1];
    upNext.choose();
    next.id = "changed";
    pending.resolve([addon("a", row("old", "Old listing 1080p WEB-DL"))]);
    await flush();
    assert.equal(f.played.length, 1);
    assert.doesNotMatch(host.innerHTML, /Old listing/);
    assert.equal(f.calls("changed"), 0);
  } finally { closeDetail(); }
});

test("Up next emits only enabled fields, rechecks spoiler-safe mode and respects autoplay withdrawal", async () => {
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  f.meta = async () => ({ ...series, videos: series.videos.map((v, i) => i === 1 ? {
    ...v, title: "A quiet morning", overview: "A new dawn", thumbnail: "https://still.invalid/next.jpg",
  } : v) });
  const settings = globalThis.detailSettings;
  const { activeProfile } = await import("./profiles.ts");
  let key;
  try {
    globalThis.detailSettings = { spoilerSafe: false };
    await watchEpisode(newHost(), 1);
    const { upNext } = f.played[0].options;
    const { upNextSettings } = await import("./upNext.ts");
    const edit = () => upNextSettings(activeProfile().id);
    key = (await import("./viewerLocal.ts")).viewerLocal("up-next").key;
    assert.equal(upNext.automatic(), true);
    const fields = ["title", "description", "artwork"];
    for (const field of fields) {
      assert.equal(edit().toggle(field), true);
      const card = upNext.read();
      assert.equal(card[field], undefined);
      for (const other of fields.filter(k => k !== field)) assert.ok(card[other]);
      assert.equal(edit().toggle(field), true);
    }
    globalThis.detailSettings = { spoilerSafe: true };
    assert.doesNotMatch(JSON.stringify(upNext.read()), /morning|dawn|still\.invalid/);
    assert.equal(edit().toggle("autoplay"), true);
    assert.equal(upNext.automatic(), false);
    assert.equal(upNext.read().autoplay, false);
    localStorage.setItem(key, "damaged");
    assert.equal(upNext.automatic(), false);
    assert.doesNotMatch(JSON.stringify(upNext.read()), /morning|dawn|still\.invalid/);
  } finally {
    if (key) localStorage.removeItem(key);
    globalThis.detailSettings = settings;
    closeDetail();
  }
});

test("Up next cannot warm, preload or play a destination whose ID changed after the player opened", async () => {
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  try {
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    const start = f.played[0].options;
    start.browse.episodes()[1].id = "different";
    start.onPrepareNextEpisode();
    await start.onPreloadNextEpisode();
    start.onNextEpisode();
    await flush();
    assert.equal(f.calls("different"), 0);
    assert.equal(f.played.length, 1);
  } finally { closeDetail(); }
});

test("Up next abandons a pending Play next if the destination identity changes", async () => {
  const pending = deferred();
  const f = fixture(id => id === "tt7:1:2" ? pending.promise : [addon("a", row(id, "A 1080p WEB-DL"))]);
  try {
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    const start = f.played[0].options;
    const next = start.browse.episodes()[1];
    start.onNextEpisode();
    next.id = "changed";
    pending.resolve([addon("a", row("old", "A 1080p WEB-DL"))]);
    await flush();
    assert.equal(f.played.length, 1);
    assert.equal(f.calls("changed"), 0);
  } finally { closeDetail(); }
});

test("Up next never discloses concealed metadata on a pending, empty, or quality-held Play next", async () => {
  for (const mode of ["pending", "empty", "held"]) {
    const pending = deferred();
    const f = fixture(id => id === "tt7:1:2" ?
      mode === "pending" ? pending.promise : mode === "empty" ? [] : [addon("a", row(id, "A 720p WEB-DL"))]
      : [addon("a", row(id, "A 1080p WEB-DL"))]);
    f.meta = async () => ({ ...series, videos: series.videos.map((v, i) => i === 1 ? {
      ...v, title: "Unseen secret", overview: "The hidden arrival", thumbnail: "https://still.invalid/secret.jpg",
    } : v) });
    const host = newHost();
    try {
      await watchEpisode(host, 1);
      firstFrame(f, 0, 1920, 1080);
      f.played[0].options.onNextEpisode();
      await flush();
      assert.equal(f.played.length, 1);
      assert.doesNotMatch(host.innerHTML, /Unseen secret|hidden arrival|still\.invalid/, mode);
    } finally { closeDetail(); pending.resolve([]); await flush(); }
  }
});

test("Up next honours an autoplay withdrawal during a lookup without disabling an explicit Play next", async () => {
  const { activeProfile } = await import("./profiles.ts");
  const { upNextSettings } = await import("./upNext.ts");
  const { viewerLocal } = await import("./viewerLocal.ts");
  for (const reason of ["eof", undefined]) {
    const pending = deferred();
    const f = fixture(id => id === "tt7:1:2" ? pending.promise : [addon("a", row(id, "A 1080p WEB-DL"))]);
    let key;
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 1920, 1080);
      const start = f.played[0].options;
      key = viewerLocal("up-next").key;
      start.onNextEpisode(reason);
      assert.equal(upNextSettings(activeProfile().id).toggle("autoplay"), true);
      pending.resolve([addon("a", row("next", "A 1080p WEB-DL"))]);
      await flush();
      assert.equal(f.played.length, reason === "eof" ? 1 : 2);
      assert.equal(f.calls("tt7:1:2"), 1);
    } finally {
      if (key) localStorage.removeItem(key);
      closeDetail();
    }
  }
});

test("saving data still prepares the next episode and reuses its listing", async () => {
  const f = fixture(id => [addon("a", row(id, "A 1080p WEB-DL"))]);
  try {
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 1920, 1080);
    localStorage.setItem("vortx.network-use.v1", "always");
    f.played[0].options.onPrepareNextEpisode();
    await flush();
    assert.equal(f.calls("tt7:1:2"), 1);
    f.played[0].options.onNextEpisode();
    await flush();
    assert.equal(f.played[1]?.url, row("tt7:1:2", "A 1080p WEB-DL").url);
    assert.equal(f.calls("tt7:1:2"), 1);
  } finally { localStorage.removeItem("vortx.network-use.v1"); closeDetail(); }
});

for (const [event, joined] of [["vortx:network-use", false], ["vortx:network-use", true], ["offline", false], ["offline", true]]) {
  test(event + " during preparation respects the owner of Next, joined " + joined, async () => {
    const pending = deferred();
    let nextRequests = 0;
    const f = fixture(id => id === "tt7:1:2" && ++nextRequests === 1
      ? pending.promise : [addon("a", row(id, "A 1080p WEB-DL"))]);
    const previous = globalThis.window;
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 1920, 1080);
      if (!previous) globalThis.window = new EventTarget();
      const player = f.played[0].options;
      player.onPrepareNextEpisode();
      if (joined) player.onNextEpisode();
      localStorage.setItem("vortx.network-use.v1", "always");
      window.dispatchEvent(new Event(event));
      if (!joined) player.onNextEpisode();
      await flush();
      assert.equal(nextRequests, event === "offline" && !joined ? 2 : 1);
      pending.resolve([addon("a", row("tt7:1:2", "A 1080p WEB-DL"))]);
      await flush();
      await flush();
      assert.equal(f.played.length, 2);
    } finally {
      pending.resolve([]);
      localStorage.removeItem("vortx.network-use.v1");
      if (!previous) delete globalThis.window;
      closeDetail();
    }
  });
}

function episodeLink(number, hash, leaf, language = "", cut = "2160p x264 10bit Joy") {
  const filename = `Harbour S01E0${number} ${number === 1 ? "Pilot" : "The Crossing"} (${cut}).mp4`;
  return { name: "Torrentio\n2160p" + (language && " " + language), url: `https://media.invalid/${leaf}/${encodeURIComponent(filename)}`,
    description: filename + "\n👤 27 💾 1.41 GB ⚙️ Index",
    behaviorHints: { filename, bingeGroup: "torrentio|" + hash.repeat(40) } };
}

test("a prepared release plays immediately while a different per-file tag needs EOF and one fresh listing", async () => {
  for (const [language, nextLanguage, observed, hash] of [
    ["English", "", ["en"], "b"], ["English", "", ["en-GB"], "a"],
    ["", "", ["en"], "b"], ["English", "English", [], "b"],
  ]) {
    const from = episodeLink(1, "a", "first", language);
    const prepared = episodeLink(2, hash, "prepared", nextLanguage);
    const expired = episodeLink(2, "c", "expired", nextLanguage);
    expired.url += "?e=1";
    const fresh = episodeLink(2, hash, "fresh", nextLanguage);
    fresh.url += "?e=9999999999&sig=6y_7a-B";
    const f = fixture(id => id.endsWith(":1") ? [addon("a", from)] :
      [addon("a", ...(f.refreshes.length ? [expired, fresh] : [prepared]))]);
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 3840, 2160);
      const start = f.played[0].options;
      if (observed.length === 1) start.onMainEnglish?.(from.url, { width: 3840, height: 2160, current: () => true });
      start.onSourceMedia(from.url, { width: 3840, height: 2160, audio: observed, captions: [], seconds: 1200 });
      start.onPrepareNextEpisode(); await flush();
      const same = hash === "a";
      const offer = await start.onPreloadNextEpisode();
      assert.equal(offer?.url, same ? prepared.url : undefined);
      assert.equal(f.calls("tt7:1:2"), 1);
      assert.equal(f.played.length, 1);
      start.onNextEpisode("eof"); await flush();
      assert.deepEqual(f.refreshes, same ? [] : ["tt7:1:2"]);
      assert.equal(f.calls("tt7:1:2"), same ? 1 : 2);
      assert.equal(f.played[1]?.url, same ? prepared.url : fresh.url);
      assert.equal(f.played[1].options.continuity.minimumHeight, 2160);
      assert.equal(f.played[1].options.continuity.language, "en");
      assert.equal(f.played[1].options.continuity.requireMainEnglish, !same && !nextLanguage);
      assert.equal(f.played[1].options.continuity.allowUnknownAudio, true);
      assert.deepEqual(f.played[1].options.fallbacks, [same ? prepared.url : fresh.url]);
    } finally { closeDetail(); }
  }
});

test("a silent re-list keeps a verified first file at EOF while its evidence is current", async () => {
  for (const mode of ["Request timed out", "HTTP 429", "No sources", "HTTP 403", "Invalid sources",
    "first incomplete", "second incomplete", "expired", "track changed", "account", "filter", "duplicate"]) {
    const from = episodeLink(1, "a", "first", "English"), next = episodeLink(2, "b", "next");
    const first = addon("a", next), fresh = deferred();
    if (mode === "first incomplete") first.incompleteIdentity = true;
    if (mode === "expired") next.url += "?e=1";
    const f = fixture(id => id.endsWith(":1") ? [addon("a", from)] : f.refreshes.length ? fresh.promise : [first]);
    try {
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 3840, 2160);
      const start = f.played[0].options;
      let current = true;
      start.onMainEnglish(from.url, { width:3840, height:2160, current:() => current });
      start.onPrepareNextEpisode(); await flush();
      start.onNextEpisode("eof"); await flush();
      if (mode === "track changed") current = false;
      if (mode === "account") f.account++;
      if (mode === "filter") globalThis.detailSettings.hideWords = "crossing";
      const issue = /^(HTTP |Request |No |Invalid )/.test(mode) ? mode : "Request timed out";
      const latest = { ...addon("a"), issue, incompleteIdentity: mode === "second incomplete" };
      fresh.resolve(mode === "duplicate" ? [latest, addon("b", { ...next })] : [latest]);
      await flush();
      const usable = ["Request timed out", "HTTP 429", "No sources"].includes(mode);
      assert.equal(f.played[1]?.url, usable ? next.url : undefined, mode);
      assert.equal(f.calls("tt7:1:2"), 2, mode);
    } finally { globalThis.detailSettings = {}; closeDetail(); }
  }
});

test("a cold per-file candidate cannot outrank a strict refreshed match or start on an explicit press", async () => {
  for (const mode of ["strict", "press", "stale", "account", "audio", "filter", "language only", "failure", "resize",
    "changed row", "changed file", "hidden identities", "retired checks", "inventory only", "track changed"]) {
    const from = episodeLink(1, "a", "first", "English"), next = episodeLink(2, "b", "next");
    const strict = episodeLink(2, "a", "strict", "English");
    const fresh = deferred();
    const f = fixture(id => id.endsWith(":1") ? [addon("a", from)] : f.refreshes.length ? fresh.promise : [addon("a", next)]);
    try {
      globalThis.detailSettings = { preferredAudioOnly: mode === "language only" };
      await watchEpisode(newHost(), 1);
      const options = f.played[0].options;
      firstFrame(f, 0, 3840, 2160);
      let main = true;
      if (mode !== "inventory only") options.onMainEnglish?.(from.url, { width: 3840, height: 2160, current: () => main });
      options.onSourceMedia(from.url, { width: 3840, height: 2160, audio: ["en"], captions: [], seconds: 1200 });
      if (mode === "failure") options.onSourceOutcome(from.url, { kind: "failed", code: 4 });
      if (mode === "resize") options.continuity.measured(7680, 4320);
      options.onNextEpisode(mode === "press" ? undefined : "eof"); await flush();
      assert.equal(f.played.length, 1);
      if (mode === "failure") { assert.deepEqual(f.refreshes, []); continue; }
      assert.deepEqual(f.refreshes, ["tt7:1:2"]);
      if (mode === "account") ++f.account;
      if (mode === "audio") options.continuity.audioChanged();
      if (mode === "track changed") main = false;
      if (mode === "filter") globalThis.detailSettings.hideWords = "crossing";
      if (mode === "changed row") from.url = "https://media.invalid/changed.mp4";
      if (mode === "changed file") {
        from.behaviorHints.filename = from.behaviorHints.filename.replace("Pilot", "Another");
        from.description = from.behaviorHints.filename;
      }
      if (mode === "retired checks") f.checksRetired = true;
      const group = addon("a", ...(mode === "strict" ? [next, strict] : mode === "stale" ? [] : [next]));
      if (mode === "hidden identities") group.incompleteIdentity = true;
      fresh.resolve([group]);
      await flush();
      assert.equal(f.calls("tt7:1:2"), 2);
      assert.equal(f.played[1]?.url, mode === "strict" ? strict.url : undefined, mode);
    } finally { globalThis.detailSettings = {}; closeDetail(); }
  }
});

test("EOF rejects ambiguous files, contradictory languages and unsupported routes across the full refreshed listing", async () => {
  const from = episodeLink(1, "a", "first", "English");
  const match = episodeLink(2, "b", "next");
  const other = episodeLink(3, "c", "wrong");
  const hints = extra => ({ ...match, behaviorHints: { ...match.behaviorHints, ...extra } });
  const signed = { ...match, url: match.url + "?sig=other" };
  const cases = [
    ["missing observation", [match], []], ["mixed observation", [match], ["en", "de"]],
    ["foreign", [episodeLink(2, "b", "next", "French")]], ["dual", [episodeLink(2, "b", "next", "English + JPN")]],
    ["foreign language field", [{ ...match, title: "Language: Japanese" }]],
    ["conflicting file", [hints({ filename: other.behaviorHints.filename })]],
    ["conflicting title", [{ ...match, title: other.behaviorHints.filename }]],
    ["multi-episode", [hints({ filename: match.behaviorHints.filename.replace("E02", "E02-E03") })]],
    ["unknown file", [hints({ filename: "Harbour 2160p.mp4" })]],
    ["hidden duplicate", [match, { ...other, url: signed.url, title: "omit" }]],
    ["physical duplicate", [hints({ videoHash: "1".repeat(16) }), { ...other,
      behaviorHints: { ...other.behaviorHints, videoHash: "1".repeat(16) } }]],
    ["replay", [{ ...match, url: from.url + "?exp=9999999999" }]],
    ["lower", [episodeLink(2, "b", "next", "", "720p x264 10bit Joy")]],
    ["team", [episodeLink(2, "b", "next", "", "2160p x264 10bit Other")]],
    ["wrong installation", [match]], ["unknown group", [hints({ bingeGroup: "other|" + "b".repeat(40) })]],
    ["short hash", [hints({ bingeGroup: "torrentio|" + "b".repeat(39) })]],
    ["non ASCII", [hints({ bingeGroup: "torrentıo|" + "b".repeat(40) })]],
    ["raw torrent", [{ ...match, url: undefined, infoHash: "b".repeat(40), fileIdx: 0 }]],
    ["cached", [episodeLink(2, "b", "next", "[RD+]")]],
    ["protected", [{ ...match, licenseUrl: "https://media.invalid/license" }]],
    ["insecure", [{ ...match, url: "http://media.invalid/next.mp4" }]],
    ["redirect", [{ ...match, url: "https://media.invalid/redirect?url=next.mp4" }]],
    ["wrong path", [{ ...match, url: "https://media.invalid/Harbour.S01E03.mp4" }]],
    ["wrong query", [{ ...match, url: match.url + "?filename=Harbour.S01E03.mp4" }]],
    ["blocked", [hints({ notWebReady: true })]],
    ["provider change", [{ ...match, name: "[AD] " + match.name }]],
    ["false resolution", [{ ...match, description: match.description.replace("1.41 GB", "10 MB") }]],
    ["contrary audio", [{ ...match, url: match.url + "?audio=fr" }]],
    ["contrary team", [{ ...match, title: "Team: Other" }]],
    ["range in filename", [hints({ filename: match.behaviorHints.filename.replace("E02 ", "E02.03 ") })]],
  ];
  for (const [label, rows, audio = ["en"]] of cases) {
    const f = fixture(id => id.endsWith(":1") ? [addon("a", from)] : [addon(label === "wrong installation" ? "b" : "a", ...rows)]);
    try {
      globalThis.detailSettings = { hideWords: "omit" };
      await watchEpisode(newHost(), 1);
      firstFrame(f, 0, 3840, 2160);
      const start = f.played[0].options;
      start.onSourceMedia(from.url, { width: 3840, height: 2160, audio, captions: ["en"], seconds: 1200 });
      start.onNextEpisode("eof"); await flush();
      assert.equal(f.played.length, 1, label);
      assert.deepEqual(f.refreshes, ["tt7:1:2"], label);
    } finally { globalThis.detailSettings = {}; closeDetail(); }
  }
});

test("a verified scene release needs no extra lookup when the filename drops only an English tag", async () => {
  const scene = (number, hash, language, cut) => {
    const link = episodeLink(number, hash, "scene" + number + hash);
    const file = `Harbour.S01E0${number}.2160p.${language}${cut}.x264-Crew.mp4`;
    return { ...link, url: `https://media.invalid/${hash.repeat(32)}.mp4`, description: file,
      behaviorHints: { ...link.behaviorHints, filename: file } };
  };
  const from = scene(1, "a", "English.", "WEB-DL");
  const next = scene(2, "b", "", "WEB-DL");
  const lower = scene(2, "c", "", "WEBRip");
  const f = fixture(id => id.endsWith(":1") ? [addon("a", from)] : [addon("a", lower, next)]);
  try {
    await watchEpisode(newHost(), 1);
    firstFrame(f, 0, 3840, 2160);
    const start = f.played[0].options;
    start.onMainEnglish?.(from.url, { width: 3840, height: 2160, current: () => true });
    start.onSourceMedia(from.url, { width: 3840, height: 2160, audio: ["en"], captions: [], seconds: 1200 });
    start.onNextEpisode("eof"); await flush();
    assert.deepEqual(f.refreshes, []);
    assert.equal(f.played[1]?.url, next.url);
  } finally { closeDetail(); }
});

for (const named of [false, true]) test(`Easynews cold Next uses observed main English for a ${named ? "named" : "hash-backed"} file`, async t => {
  const easyNewsFile = (number, route, english) => {
    const filename = `Harbour S01E0${number} 2160p WEB-DL x264-Crew.${named ? "webm" : "mp4"}`;
    return {
      url: `https://media.invalid/${named ? encodeURIComponent(filename) : route}`, name: "Easynews 2160p" + (english ? " English" : ""), description: "",
      behaviorHints: {
        filename, bingeGroup: "edition", videoSize: 4_000_000_000,
        ...(!named && { videoHash: `abcdef012345678${number}` }),
      },
    };
  };
  const from = easyNewsFile(1, "easy-one", true), next = easyNewsFile(2, "easy-two", false);
  const f = await openNews(t, id => [addon(newsBase, id.endsWith(":1") ? from : next)]);
  try {
    firstFrame(f, 0, 3840, 2160);
    const start = f.played[0].options;
    assert.equal(typeof start.onMainEnglish, "function");
    start.onMainEnglish(from.url, { width: 3840, height: 2160, current: () => true });
    start.onSourceMedia(from.url, { width: 3840, height: 2160, audio: ["en"], captions: [], seconds: 1200 });
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played[1]?.url, next.url);
  } finally { closeDetail(); }
});

function namedNews(number, prefix = "Harbour.S01E0", extra = {}) {
  const filename = `${prefix}${number}.2160p.WEB-DL.x264-Crew.mp4`;
  return { name: "Easynews 2160p", description: "", url: "https://media.invalid/" + encodeURIComponent(filename),
    behaviorHints: { filename, bingeGroup: "edition", videoSize: 4_000_000_000 }, ...extra };
}

for (const [total, count] of [[1, 1], [85, 5], [89, 6], [92, 7]]) {
  test(`EOF ranks ${count} verified named files among ${total} rows without requiring the browser to expose audio tracks`, async t => {
    const files = n => ["Harbour.S01E0", "Harbour S01E0", "Harbour_S01E0", "Harbour-S01E0",
      "Harbour.S1E0", "Harbour.S01E", "Harbour.S1E"].slice(0, count).map(prefix => namedNews(n, prefix));
    const rows = n => [
      ...Array.from({ length: total - count }, (_, i) => row(`other-${i}`, "2160p WEB-DL", {
        behaviorHints: { bingeGroup: "other" },
      })),
      ...files(n),
    ];
    const f = await openNews(t, id => [addon(newsBase, ...(id.endsWith(":1") ? [namedNews(1)] : rows(+id.at(-1))))]);
    for (const n of [2, 3]) {
      const { options, url } = f.played[n - 2];
      firstFrame(f, n - 2, 3840, 2160);
      if (n === 2) options.onMainEnglish(url, { width: 3840, height: 2160, current: () => true });
      options.onPrepareNextEpisode(); await flush();
      assert.equal(await options.onPreloadNextEpisode(), null);
      options.onNextEpisode("eof"); await flush();
      const play = f.played[n - 1];
      assert.ok(files(n).some(candidate => candidate.url === play?.url), "only the requested episode and watched cut");
      assert.equal(play.options.item.resumeId, `tt7:1:${n}`);
      assert.equal(play.options.continuity.requireMainEnglish, false);
      assert.equal(play.options.continuity.allowUnknownAudio, true);
      assert.equal(play.options.continuity.minimumHeight, 2160);
      assert.deepEqual(play.options.fallbacks, files(n).map(row => row.url));
    }
    assert.deepEqual(f.refreshes, []);
  });
}

test("a resumed episode can advance after its first frame retires the original Home offer", async t => {
  const previous = globalThis.location;
  globalThis.location = { origin: "https://shell.invalid", hash: "#/detail/series/tt7" };
  t.after(() => { closeDetail(); globalThis.location = previous; });
  const from = namedNews(1), next = namedNews(2);
  const f = fixture(id => [addon("a", id.endsWith(":1") ? from : next)]);
  let offered = true;
  await openDetail(newHost(), [], "series", series.id, null, undefined, undefined, undefined, {
    entry: { id: series.id, type: "series", resumeId: "tt7:1:1", position: 401, duration: 1200 },
    current: () => offered,
  });
  const start = f.played[0]?.options;
  assert.equal(start?.continuity.requiredStart, 401);
  start.continuity.measured(3840, 2160);
  firstFrame(f, 0, 3840, 2160);
  offered = false;
  start.onMainEnglish(from.url, { width: 3840, height: 2160, current: () => true });
  start.onNextEpisode("eof"); await flush();
  assert.equal(f.played[1]?.url, next.url);
  assert.equal(f.played[1].options.continuity.requireMainEnglish, false);
  assert.equal(f.played[1].options.continuity.allowUnknownAudio, true);
});

for (const mode of ["renewed", "unknown URL", "withdrawn", "changed row", "other route"]) {
  test(`after a recovery reload only the verified playing file can supply main English (${mode})`, async t => {
    const original = namedNews(1, undefined, { name: "Easynews 2160p English" });
    original.behaviorHints.videoHash = "1234567890abcdef";
    original.url += "?token=old";
    const fresh = { ...original, url: original.url.replace("token=old", "token=new") };
    if (mode === "other route") fresh.url = fresh.url.replace("media.invalid/", "media.invalid/another/");
    const next = namedNews(2);
    let first = true;
    const f = await openNews(t, id => {
      if (!id.endsWith(":1")) return [addon(newsBase, next)];
      const item = first ? original : fresh;
      first = false;
      return [addon(newsBase, item)];
    });
    const start = f.played[0].options;
    firstFrame(f, 0, 3840, 2160);
    start.onSourceOutcome(original.url, { kind: "failed", code: 2 });
    const renewed = await retryNews(start, 2160);
    assert.equal(renewed, fresh.url);
    start.onSourceOutcome(renewed, { kind: "played", width: 3840, height: 2160 });
    let active = true;
    start.onMainEnglish(mode === "unknown URL" ? renewed + "2" : renewed,
      { width: 3840, height: 2160, current: () => active });
    if (mode === "withdrawn") active = false;
    if (mode === "changed row") fresh.name = "Easynews 2160p French";
    start.onNextEpisode("eof"); await flush();
    // The already confirmed media remains valid when an optional English
    // track observation disappears. Changing the actual renewed file retires it.
    assert.equal(f.played[1]?.url, mode === "changed row" ? undefined : next.url);
    if (mode === "changed row") assert.ok(currentHost.innerHTML.includes(HELD_NOTE));
  });
}

for (const mode of ["unobserved", "foreign", "duplicate", "title conflict", "size conflict", "other release", "lower", "other episode"]) {
  test(`EOF checks each named file independently before offering sources (${mode})`, async t => {
    const from = namedNews(1), a = namedNews(2), b = namedNews(2, "Harbour S01E0");
    const url = file => file.url = "https://media.invalid/" + encodeURIComponent(file.behaviorHints.filename);
    if (mode === "title conflict") {
      b.behaviorHints.filename = b.behaviorHints.filename.replace(".2160p", ".Another.2160p");
      url(b);
    }
    if (mode === "size conflict") b.behaviorHints.videoSize++;
    for (const candidate of [a, b]) {
      if (mode === "foreign") candidate.description = "French";
      if (mode === "other release") candidate.behaviorHints.bingeGroup = "other";
      if (mode === "lower") {
        candidate.name = "Easynews 1080p";
        candidate.behaviorHints.filename = candidate.behaviorHints.filename.replace("2160p", "1080p");
        url(candidate);
      }
      if (mode === "other episode") {
        candidate.behaviorHints.filename = candidate.behaviorHints.filename.replace("E02", "E03");
        url(candidate);
      }
    }
    const candidates = mode === "duplicate" ? [a, { ...a, url: a.url + "?file=other" }] : [a, b];
    const f = await openNews(t, id => [addon(newsBase, ...(id.endsWith(":1") ? [from] : candidates))]);
    firstFrame(f, 0, 3840, 2160);
    const start = f.played[0].options;
    if (mode !== "unobserved") start.onMainEnglish(from.url, { width: 3840, height: 2160, current: () => true });
    start.onNextEpisode("eof"); await flush();
    if (["unobserved", "duplicate", "title conflict", "size conflict", "foreign", "other release"].includes(mode)) {
      assert.equal(f.played[1]?.url, a.url, "the first identified member remains playable");
      assert.equal(f.played[1].options.continuity.allowUnknownAudio, true);
      assert.deepEqual(f.refreshes, []);
      return;
    }
    assert.equal(f.played.length, 1);
    assert.equal(f.closed, 1);
    assert.ok(currentHost.innerHTML.includes(HELD_NOTE));
    const choice = currentHost.querySelector('[data-action="play-stream"]');
    assert.ok(choice);
    assert.equal(dom.document.activeElement, choice);
    if (mode === "lower") {
      await handleDetailClick(choice);
      assert.equal(f.played[1].options.item.resumeId, "tt7:1:2");
    }
  });
}

test("the cold episode matches only one signed file and one provider on each side of EOF", async () => {
  const cases = [
    ["expired e", row => { row.url += "?e=1"; }],
    ["mixed expiry", row => { row.url += "?exp=9999999999&e=1"; }],
    ["malformed e", row => { row.url += "?e=tomorrow"; }],
    ["redirect alias", row => { row.url += "?redirect_url=https%3A%2F%2Fmedia.invalid%2FS01E03.mp4"; }],
    ["location", row => { row.url += "?location=Harbour.S01E03.mp4"; }],
    ["arbitrary selector", row => { row.url += "?track=3"; }],
    ["embedded selector", row => { row.url += "?sig=next%3Fvideo%3D3"; }],
    ["contrary title provider", row => { row.title = "[AD] direct"; }],
    ["contrary description provider", row => { row.description += "\n[RD] direct"; }],
    ["multiple providers", row => { row.name += " [AD] [RD]"; }],
    ["unsupported audio code", row => { row.title = "NLD"; }],
    ["unsupported audio subtag", row => { row.title = "nl"; }],
    ["unrecognized audio", row => { row.title = "CYM"; }],
    ["different title", row => { row.title = "Wrong Show " + row.behaviorHints.filename.match(/S01E0\d/)[0]; }],
    ["different movie", row => { row.url = "https://media.invalid/Another.Movie.2020.2160p.mp4"; }],
    ["different file", row => { row.url = "https://media.invalid/Unrelated.mp4"; }],
    ["embedded slash", row => { row.url = row.url.replace("/media/", "/wrong%2F"); }],
    ["alternate media path", row => { row.url = row.url.replace("/media/", "/Other.Movie.2020.mp4/"); }],
    ["alternate show path", row => { row.url = row.url.replace("/media/",
      "/Other.Show." + row.behaviorHints.filename.match(/S01E0\d/)[0] + "/"); }],
    ...["NLD", "nl", "[AD]"].map(tag => ["embedded claim " + tag, row => {
      row.behaviorHints.filename = row.behaviorHints.filename.replace(" (2160p", " " + tag + " (2160p");
      row.description = row.behaviorHints.filename;
      row.url = "https://media.invalid/media/" + encodeURIComponent(row.behaviorHints.filename);
    }]),
  ];
  const failed = [];
  for (const side of ["incoming", "outgoing"]) for (const [name, alter] of cases) {
    const from = episodeLink(1, "a", "first", "English"), next = episodeLink(2, "b", "second");
    for (const row of [from, next]) row.url = "https://media.invalid/media/" + encodeURIComponent(row.behaviorHints.filename);
    alter(side === "incoming" ? next : from);
    const f = fixture(id => [addon("a", id.endsWith(":1") ? from : next)]);
    try {
      await watchEpisode(newHost(), 1);
      const start = f.played[0].options;
      firstFrame(f, 0, 3840, 2160);
      start.onMainEnglish?.(from.url, { width: 3840, height: 2160, current: () => true });
      start.onSourceMedia(from.url, { width: 3840, height: 2160, audio: ["en"], captions: [], seconds: 1200 });
      start.onNextEpisode("eof"); await flush();
      if (f.played.length !== 1) failed.push([side, name]);
      assert.ok(f.refreshes.length <= 1);
    } finally { closeDetail(); }
  }
  assert.deepEqual(failed, []);
});

test("the EOF match uses the played identity after its deadline but never reuses or opens an expired link", async () => {
  const failures = [];
  for (const [outgoing, incoming, ok, invalidAnchor = false] of [
    ["?s=1&e=1&expires=1099999999", "?s=1&e=2&exp=9999999999", true],
    ["?season=01&episode=01", "?season=1&episode=2&e=9999999999", true],
    ["?s=1&e=2", "?s=1&e=2", false, true],
    ["?s=1&e=1", "?s=1&episode=3", false],
    ["?season=1&episode=1", "?s=1&e=2&episode=2", false],
    ["?s=1&e=1", "?s=1&e=2&exp=1099999999", false],
    ["?s=1&e=1", "?s=1&e=2&location=wrong", false],
    ["?e=1099999999", "", true],
    ["?exp=1099999999&sig=old", "?expires=9999999999&sig=new", true],
    ["?expire=1099999999000", "?e=9999999999000", true],
    ["?expiry=1099999999", "?e=1099999999", false],
    ["?expires=1099999999", "?exp=1099999999", false],
    ["?e=1099999999&exp=9999999999", "", false],
    ["?e=1099999999&location=wrong", "", false],
    // An invalid watched query now rules out both an anchor and an automatic refresh.
    ["?e=0000000000", "", false, true],
    ["?e=invalid", "", false, true],
  ]) {
    const from = episodeLink(1, "a", "first", "English"), next = episodeLink(2, "b", "second");
    from.url += outgoing;
    next.url += incoming;
    const f = fixture(id => [addon("a", id.endsWith(":1") ? from : next)]);
    try {
      await watchEpisode(newHost(), 1);
      const start = f.played[0].options;
      firstFrame(f, 0, 3840, 2160);
      start.onMainEnglish(from.url, { width: 3840, height: 2160, current: () => true });
      start.onNextEpisode("eof"); await flush();
      assert.deepEqual(f.refreshes, invalidAnchor ? [] : ["tt7:1:2"], outgoing + " into " + incoming);
      if (f.played[1]?.url !== (ok ? next.url : undefined)) failures.push([outgoing, incoming]);
      if (f.played[1]) assert.deepEqual(f.played[1].options.fallbacks, [next.url]);
    } finally { closeDetail(); }
  }
  assert.deepEqual(failures, []);
});

test("a verified series title is separate from the selected English audio and contrary URL language", async () => {
  for (const mode of ["title", "language path", "contrary tag", "unverified title", "disabled English"]) {
    const from = episodeLink(1, "a", "first", "English"), next = episodeLink(2, "b", "second");
    for (const row of [from, next]) {
      const title = row === from ? "Russian Doll" : "Russian.Doll";
      const file = row.behaviorHints.filename.replace("Harbour", title);
      row.description = row.description.replace(row.behaviorHints.filename, file);
      row.behaviorHints.filename = file;
      row.url = "https://media.invalid/media/" + encodeURIComponent(file);
    }
    if (mode === "language path") next.url = next.url.replace("/media/", "/French/");
    if (mode === "contrary tag") next.title = "French";
    const f = fixture(id => [addon("a", id.endsWith(":1") ? from : next)]);
    f.meta = async () => ({ ...series, name: mode === "unverified title" ? "Other Series" : "Russian Doll" });
    try {
      await watchEpisode(newHost(), 1);
      const start = f.played[0].options;
      firstFrame(f, 0, 3840, 2160);
      if (mode !== "disabled English") start.onMainEnglish(from.url, { width: 3840, height: 2160, current: () => true });
      start.onSourceMedia(from.url, { width: 3840, height: 2160, audio: ["en", "fr"], captions: [], seconds: 1200 });
      start.onNextEpisode("eof"); await flush();
      assert.equal(f.played[1]?.url, mode === "title" ? next.url : undefined, mode);
      assert.ok(f.refreshes.length <= 1);
    } finally { closeDetail(); }
  }
});

function releaseMember(n, tag = "", { label = "[RD+] 4K", team = "-Crew", path = "media", height = "2160p.", release = "edition" } = {}) {
  const filename = `Harbour.S01E0${n}.${height}WEB-DL.${tag}x264${team}.mp4`;
  return { name: label, url: `https://media.invalid/${path}/${filename}`,
    behaviorHints: { filename, bingeGroup: release, videoSize: 3_000_000_000 } };
}

test("a later preparation can replace an older alternate with the watched team", async t => {
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  for (const mode of ["other release", "same release", "incomplete", "team", "empty", "timeout", "pending"]) {
    const from = releaseMember(1), good = releaseMember(2);
    const spare = releaseMember(2, "", { team:"-Other", release:mode === "other release" ? "other" : "edition" });
    const first = addon("a", mode === "team" ? good : spare), fresh = deferred();
    if (mode === "incomplete") first.incompleteIdentity = true;
    const id = "tt7:1:2";
    const f = fixture(key => key !== id ? [addon("a", from)] : f.calls(id) === 1 ? [first] : fresh.promise);
    try {
      await watchEpisode(newHost(), 1);
      const start = episodeFrame(f);
      start.onPrepareNextEpisode(); await flush();
      now += 19_000;
      start.onPrepareNextEpisode(); await flush();
      assert.equal(f.calls(id), 1, mode);
      now += 41_000;
      start.onPrepareNextEpisode(); start.onPrepareNextEpisode(); await flush();
      const reads = mode === "team" ? 1 : 2;
      assert.equal(f.calls(id), reads, mode);
      const silent = mode === "timeout" || mode === "empty";
      if (mode === "pending") start.onNextEpisode();
      fresh.resolve(silent ? [{ ...addon("a"), issue:mode === "empty" ? "No sources" : "Request timed out" }]
        : [addon("a", spare, good)]);
      await flush();
      if (mode !== "pending") {
        start.onPrepareNextEpisode(); await flush();
        start.onNextEpisode(); await flush();
      }
      assert.equal(f.played[1]?.url, silent || mode === "pending" ? spare.url : good.url, mode);
      assert.equal(f.calls(id), reads, mode);
    } finally { closeDetail(); }
  }
});

function episodeFrame(f, index = 0, language = "", current = () => true) {
  const { options, url } = f.played[index];
  options.onSourceOutcome(url, { kind: "played", width: 3840, height: 2160 }, { language, current });
  return options;
}

for (const [total, count, mode] of [[105, 8, "plain"], [101, 6, "unknown"], [92, 6, "plain"], [101, 6, "no preference"], [97, 9, "multi"], [97, 9, "no team"],
  [97, 9, "no service"], [97, 9, "badge only"], [97, 9, "French viewer"], [97, 9, "Japanese viewer"],
  [97, 9, "duplicate"], [97, 9, "different sizes"], [97, 9, "five hashes and eight sizes"], [97, 9, "one name"],
  [97, 9, "one matching team"], [97, 9, "different sizes with main English"], [1, 1, "plain"],
  [97, 9, "mixed languages"], [97, 9, "dual"], [97, 9, "no next service"], [97, 9, "opaque hash"]]) {
  test(`same release plays ${count} identified files among ${total} before refetch, without track metadata (${mode})`, async t => {
    const language = mode === "French viewer" ? "fr" : mode === "Japanese viewer" ? "ja" : mode === "no preference" ? "" : "en";
    const tags = mode === "multi" ? "MULTi." : mode === "unknown" ? "und." : "";
    const opts = { label: mode === "no service" ? "4K" : "[RD+] 4K", team: mode === "no team" ? "" : "-Crew" };
    const files = n => Array.from({ length: count }, (_, i) => {
      const row = releaseMember(n, tags + "V" + i + ".", { ...opts, height: mode === "badge only" ? "" : "2160p." });
      if (mode === "one name") return releaseMember(n, "V0.", { ...opts, path: "route" + i });
      if (mode === "one matching team" && i) return releaseMember(n, "V" + i + ".", { ...opts, team: "-Team" + i });
      if (mode.startsWith("different sizes")) row.behaviorHints.videoSize += i;
      if (mode === "five hashes and eight sizes") {
        row.behaviorHints.videoSize += i % 8;
        if (i < 5) row.behaviorHints.videoHash = "abcdef01234567" + n + i;
      }
      if (mode === "unknown") row.description = "Audio: Unknown";
      if (mode === "mixed languages") row.name += " MULTi English French";
      if (mode === "dual") row.name += " DUAL AUDIO";
      if (mode === "no next service") row.name = "4K";
      if (mode === "opaque hash") {
        row.name = "Easynews 4K";
        row.behaviorHints.videoHash = "abcdef01234567" + n + i;
        row.url = "https://media.invalid/opaque-" + n + "-" + i + "?token=xyz";
      }
      return row;
    });
    const from = mode === "opaque hash" ? files(1)[0] : releaseMember(1, tags, opts);
    const list = n => [
      ...Array.from({ length: total - count }, (_, i) => releaseMember(n, "English.V" + i + ".", { release: "other-" + i })),
      ...files(n), ...(mode === "duplicate" ? [releaseMember(n, "V0.", { ...opts, path: "mirror" })] : []),
    ];
    globalThis.detailSettings = { audioLang: language };
    t.after(() => { globalThis.detailSettings = {}; });
    const f = await openNews(t, id => [addon(newsBase, ...(id.endsWith(":1") ? [from] : list(+id.at(-1))))]);
    for (const n of [2, 3]) {
      const start = episodeFrame(f, n - 2);
      if (mode === "different sizes with main English") start.onMainEnglish(f.played[n - 2].url,
        { width: 3840, height: 2160, current: () => true });
      start.onPrepareNextEpisode(); await flush();
      const offer = await start.onPreloadNextEpisode();
      if (mode === "opaque hash") assert.equal(offer, null, "Usenet prepares the listing without opening the video");
      else {
        assert.equal(offer?.url, files(n)[0].url);
        assert.equal(offer.current(), true);
      }
      assert.equal(f.calls("tt7:1:" + n), 1);
      assert.equal(f.played.length, n - 1);
      start.onNextEpisode("eof"); await flush();
      const play = f.played[n - 1];
      assert.equal(play?.url, files(n)[0].url);
      assert.equal(play.options.continuity.allowUnknownAudio, true);
      assert.equal(play.options.continuity.language, language);
      assert.equal(play.options.continuity.minimumHeight, 2160);
      assert.equal(play.options.item.resumeId, "tt7:1:" + n);
      assert.deepEqual(f.refreshes, []);
    }
  });
}

for (const mode of ["declared first", "declared last", "known played", "no labels", "foreign with unknown", "explicit next",
  "foreign", "contrary played", "contrary track", "foreign label", "foreign path", "other release", "other add-on", "other service",
  "other team", "other series", "wrong episode", "wrong route", "lower", "expired", "ambiguous identity", "unsafe duplicate",
  "unsafe query", "stale", "preferred only", "hide unknown", "audio changed", "changed row", "foreign mix",
  "foreign ISO", "unsafe sibling", "label-only team conflict", "another file", "repeated exact row"]) {
  test(`the next direct member keeps known language and identity safeguards (${mode})`, async t => {
    const from = releaseMember(1, mode === "known played" || mode === "hide unknown" ? "English." : mode === "contrary played" ? "French." : "");
    const a = releaseMember(2, "V0."), known = releaseMember(2, "English.V1."), french = releaseMember(2, "French.V2.");
    let rows = [a];
    if (mode === "declared first") rows = [known, a];
    if (mode === "declared last") rows = [a, known];
    if (mode === "foreign with unknown") rows = [french, a];
    if (mode === "foreign") rows = [french];
    if (mode === "foreign label") a.description = "Language: French";
    if (mode === "foreign mix") a.name += " MULTi French Spanish";
    if (mode === "foreign ISO") a.name += " FRA";
    if (mode === "unsafe sibling") rows = [a, { ...a, url: a.url + "?file=other" }, known];
    if (mode === "repeated exact row") rows.push({ ...a });
    if (mode === "another file") a.title = "Wrong.Show.S01E02.2160p.WEB-DL.mp4";
    if (mode === "label-only team conflict") a.description = "Wrong.Show.S01E02.2160p.WEB-DL-Other";
    if (mode === "foreign path") a.url = a.url.replace("media/", "Audio.French/");
    if (mode === "other release") a.behaviorHints.bingeGroup = "other";
    if (mode === "other service") a.name = "[AD+] 4K";
    if (mode === "other team") rows = [releaseMember(2, "V0.", { team: "-Other" })];
    if (mode === "other series") rows = [JSON.parse(JSON.stringify(a).replaceAll("Harbour", "Another"))];
    if (mode === "wrong episode") rows = [releaseMember(3)];
    if (mode === "wrong route") a.url = a.url.replace("S01E02", "S01E03");
    if (mode === "lower") rows = [releaseMember(2, "", { height: "1080p.", label: "[RD+] 1080p" })];
    if (mode === "expired") a.url += "?expires=1000000000";
    if (mode === "unsafe duplicate") rows.push({ ...a, url: a.url + "?file=other" });
    if (mode === "unsafe query") a.url += "?file=other";
    if (mode === "preferred only") globalThis.detailSettings = { preferredAudioOnly: true };
    if (mode === "hide unknown") globalThis.detailLocal = { hideUnknownAudio: true };
    t.after(() => { globalThis.detailSettings = {}; globalThis.detailLocal = {}; });
    const f = await openNews(t, id => id.endsWith(":1") ? [addon(newsBase, from)] :
      [{ ...addon(mode === "other add-on" ? otherBase : newsBase, ...rows), incompleteIdentity: mode === "ambiguous identity" }]);
    let valid = true;
    const start = episodeFrame(f, 0, mode === "contrary track" ? "fr" : "", () => valid);
    if (mode === "audio changed") start.continuity.audioChanged();
    if (mode === "changed row") from.description = "French";
    if (mode === "stale") valid = false;
    start.onNextEpisode(mode === "explicit next" ? undefined : "eof"); await flush();
    const expected = mode.startsWith("declared") || mode === "unsafe sibling" ? known :
      ["known played", "no labels", "foreign with unknown", "explicit next", "repeated exact row", "contrary played",
        "contrary track", "other release", "other service", "ambiguous identity", "unsafe duplicate", "preferred only", "foreign mix"].includes(mode)
        ? a : mode === "other team" || mode.startsWith("foreign") ? rows[0] : undefined;
    assert.equal(f.played[1]?.url, expected?.url);
    if (!expected) assert.ok(currentHost.innerHTML.includes(HELD_NOTE) || currentHost.querySelector('[data-action="refresh-sources"]'));
  });
}

for (const mode of ["no preference", "same name elsewhere", "same name twice without size", "torrent duplicate", "mixed French tag",
  "dual French English", "small HD", "small 4K", "unrecognized service", "frame rate", "Turkish", "matching team", "torrent only",
  "opaque resolver", "custom headers", "foreign Turkish", "foreign French flag", "wrong file hash"]) {
  test(`a verified direct release stays with the intended episode (${mode})`, async t => {
    const hd = mode === "small HD", height = hd ? 1080 : 2160;
    const label = mode === "unrecognized service" ? "[PKP+] 4K" : mode === "same name twice without size" ? "4K" :
      hd ? "[RD+] 1080p" : "[RD+] 4K";
    const config = { height: height + "p.", label };
    const language = mode === "Turkish" ? "tr" : mode === "no preference" ? "" : "en";
    const tag = mode === "Turkish" ? "Turkish." : mode === "frame rate" ? "60p.English." : "";
    const start = releaseMember(1, tag, config);
    const row = releaseMember(2, mode === "mixed French tag" ? "MULTi.VFF." : mode === "dual French English" ? "DUAL.VFF.ENG." :
      mode === "foreign Turkish" ? "Turkish." : mode === "foreign French flag" ? "VFF." : mode.startsWith("same name") ? "English." : tag, config);
    const torrent = { ...row, infoHash: "a".repeat(40), fileIdx: 2 };
    delete torrent.url;
    let rows = [row];
    if (mode === "same name elsewhere") rows.unshift(releaseMember(2, "English.", { release: "other", label: "[AD+] 4K", path: "ad" }));
    if (mode === "same name twice without size") {
      delete row.behaviorHints.videoSize;
      rows.push({ ...row, url: row.url.replace("/media/", "/another/") });
    }
    if (mode === "torrent duplicate") rows.unshift(torrent);
    if (mode === "torrent only") rows = [torrent];
    if (mode === "matching team") {
      const higher = releaseMember(2, "", { team: "" });
      rows.unshift(JSON.parse(JSON.stringify(higher).replaceAll("WEB-DL", "BluRay.REMUX")));
    }
    if (mode.startsWith("small")) {
      row.behaviorHints.videoSize = hd ? 110_000_000 : 600_000_000;
      row.description = hd ? "110 MB" : "600 MB";
    }
    if (mode === "wrong file hash") start.behaviorHints.videoHash = row.behaviorHints.videoHash = "abcd1234abcd1234";
    if (mode === "opaque resolver") row.url = "https://media.invalid/resolve/abc/2?token=1";
    if (mode === "custom headers") row.behaviorHints.proxyHeaders = { request: { Referer: "https://another.invalid" } };
    globalThis.detailSettings = { audioLang: language };
    t.after(() => { globalThis.detailSettings = {}; });
    const f = await openNews(t, id => [addon(newsBase, ...(id.endsWith(":1") ? [start] : rows))]);
    firstFrame(f, 0, hd ? 1920 : 3840, height);
    const playing = f.played[0].options;
    playing.onPrepareNextEpisode(); await flush();
    const allowed = !["wrong file hash", "torrent only", "custom headers"].includes(mode);
    const offer = await playing.onPreloadNextEpisode();
    assert.equal(offer?.url, allowed && mode !== "opaque resolver" ? row.url : undefined);
    playing.onNextEpisode("eof"); await flush();
    assert.equal(f.played[1]?.url, allowed ? row.url : undefined);
    if (allowed) assert.deepEqual(f.refreshes, []);
    else if (mode === "torrent only") {
      assert.equal(f.closed, 1);
      assert.ok(currentHost.querySelector('[data-action="refresh-sources"]'));
    } else assert.ok(currentHost.innerHTML.includes(HELD_NOTE));
  });
}

const episodeAt = (season, episode) => ({ id: `tt7:${season}:${episode}`, season, episode });
for (const mode of ["Next","EOF","panel","prepared","season break","wrong number","different show"]) {
  test("an adjacent running number keeps the catalogue episode in Detail (" + mode + ")", async t => {
    t.after(() => closeDetail());
    const from = mode === "season break" ? episodeAt(6,31) : episodeAt(7,1);
    const to = episodeAt(7,mode === "season break" ? 1 : 2);
    const file = (n,title = "Harbour") => {
      const filename = title + ".S01E" + n + ".2160p.WEB-DL.AV1-Crew.mp4";
      return { name:"[RD+] 4K", url:"https://media.invalid/" + filename,
        behaviorHints:{ filename,bingeGroup:"edition",videoSize:1_500_000_000 } };
    };
    const right = file(144), blocked = mode === "wrong number" || mode === "different show";
    const rows = [file(145),file(142),file(143)];
    if (!blocked) rows.push(right);
    if (mode === "different show") rows.push(file(144,"Rivals"));
    const f = fixture(id => id === from.id ? [addon("a",file(143))] : [addon("a",...rows)]);
    f.meta = async () => ({ ...series, videos:[from,to] });
    await openDetail(newHost(), [],"series",series.id);
    await action("open-episode",{videoId:from.id}); await flush();
    await action("play-best");
    const start = episodeFrame(f);
    if (mode === "prepared") { start.onPrepareNextEpisode(); await flush(); }
    if (mode === "panel") start.browse.play(start.browse.episodes().find(v => v.id === to.id));
    else start.onNextEpisode(mode === "Next" ? undefined : "eof");
    await flush();
    assert.equal(f.played[1]?.url,blocked ? undefined : right.url);
    if (!blocked) {
      assert.equal(f.played[1].options.item.resumeId,to.id);
      assert.equal(f.calls(to.id),1);
    }
  });
}

function drawerRow(video, tag = "", options) {
  const item = releaseMember(video.episode, tag, options);
  item.behaviorHints.filename = item.behaviorHints.filename.replace("S01", "S0" + video.season);
  item.url = item.url.replace("S01", "S0" + video.season);
  return item;
}

for (const [mode, origin, destination] of [
  ["previous from finale", 5, 4], ["jump forward", 0, 3], ["jump back", 3, 0], ["next", 0, 1],
  ["earlier season", 5, 2], ["later season", 1, 5], ["retry", 0, 4], ["unknown then named", 2, 5],
  ["named then unknown", 4, 0], ["multi", 2, 4], ["prepared", 0, 1], ["controller previous", 4, 3],
]) for (const preferredAudioOnly of [false, true]) {
  test(`episode drawer chooses six members among 91 (${mode}, My audio ${preferredAudioOnly})`, async t => {
    globalThis.detailSettings = { preferredAudioOnly };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    const videos = [1, 2, 3, 4].map(n => episodeAt(1, n)).concat([episodeAt(2, 1), episodeAt(2, 2)]);
    const from = videos[origin], to = videos[destination];
    const played = drawerRow(from, mode === "named then unknown" ? "English." : mode === "multi" ? "Dual.Audio." : "");
    const tag = mode === "unknown then named" ? "English." : mode === "multi" ? "MULTi.TRUEFRENCH." : "und.";
    const matches = Array.from({ length: 6 }, (_, i) => drawerRow(to, tag + "V" + i + "."));
    const other = Array.from({ length: 85 }, (_, i) => drawerRow(to, "English.V" + i + ".", { release: "other-" + i }));
    const f = fixture(id => id === from.id ? [addon("a", played)] : mode === "retry" && !f.refreshes.length
      ? [addon("a", ...other.map(row => ({ ...row, url:row.url + "?e=1" })))] : [addon("a", ...other, ...matches)]);
    f.meta = async () => ({ ...series, videos });
    await openDetail(newHost(), [], "series", series.id);
    await action("open-episode", { videoId: from.id }); await flush();
    await action("play-best");
    const start = episodeFrame(f);
    if (mode === "prepared") { start.onPrepareNextEpisode(); await flush(); }
    const video = mode === "controller previous" ? start.browse.previous() : start.browse.episodes().find(v => v.id === to.id);
    assert.equal(video?.id, to.id);
    start.browse.play(video); await flush();
    assert.equal(f.played[1]?.options.item.resumeId, to.id);
    assert.equal(f.played[1].url, matches[0].url);
    assert.deepEqual(f.played[1].options.fallbacks, matches.map(row => row.url));
    assert.equal(f.played[1].options.continuity.episodeSiblings, true);
    assert.equal(f.played[1].options.continuity.minimumHeight, 2160);
    assert.deepEqual(f.refreshes, mode === "retry" ? [to.id] : []);
    assert.equal(f.calls(to.id), mode === "retry" ? 2 : 1);
  });
}

for (const mode of ["future", "duplicate coordinates", "wrong ID", "changed request", "retired viewer", "other release",
  "other provider", "foreign", "wrong season", "hidden", "strict unknown", "automatic gap"]) {
  test(`episode drawer never guesses a source (${mode})`, async t => {
    globalThis.detailSettings = { preferredAudioOnly: true, hideWords: mode === "hidden" ? "V9" : "" };
    if (mode === "strict unknown") globalThis.detailLocal = { hideUnknownAudio: true };
    t.after(() => { globalThis.detailSettings = {}; globalThis.detailLocal = {}; closeDetail(); });
    const from = episodeAt(1, 1), to = episodeAt(1, 3);
    if (mode === "future") to.released = "2999-01-01T00:00:00.000Z";
    if (mode === "wrong ID") to.id = "tt8:1:3";
    const videos = [from, to];
    if (mode === "duplicate coordinates") videos.push({ ...to, id: "duplicate" });
    const row = drawerRow(mode === "wrong season" ? episodeAt(2, 3) : to, mode === "foreign" ? "French." : "V9.",
      { release: mode === "other release" ? "different" : "edition" });
    const pending = deferred();
    const f = fixture(id => id === from.id ? [addon("a", drawerRow(from, "English."))] : pending.promise);
    f.meta = async () => ({ ...series, videos });
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    const target = start.browse.episodes().find(v => v.id === to.id);
    if (mode === "automatic gap") start.onNextEpisode?.();
    else if (target) start.browse.play(target);
    if (mode === "changed request") target.episode++;
    if (mode === "retired viewer") f.account++;
    pending.resolve([addon(mode === "other provider" ? "b" : "a", row)]);
    await flush();
    if (mode === "other release") assert.equal(f.played[1]?.url, row.url);
    else assert.equal(f.played.length, 1);
  });
}

for (const mode of ["release title", "episode description", "MKV HEVC", "EAC3 Atmos", "different container",
  "matching translated series", "year and country", "other CDN", "same local server", "port and signing fields",
  "opaque link", "resolver path", "cached hash", "extra display field", "mixed flags", "mixed label", "multi audio",
  "VOSTFR", "subtitles only", "language-like words", "numbered title", "1088 coded height", "SD", "no quality tag",
  "unlabelled route name", "1x02", "absolute", "special", "stated Japanese", "heard Japanese", "English signed twice",
  "other provider duplicates", "watched duplicate", "bad sibling", "single foreign last", "matching per-file release",
  "matching named release", "deferred dimensions", "change preferred words", "WEBRip", "missing extension", "other team labelled"]) {
  test(`prepared and explicit Next follow the file that played (${mode})`, async t => {
    globalThis.detailSettings = { audioLang: mode === "single foreign last" ? "" : "en" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    const season = mode === "special" ? 0 : 1;
    const make = n => {
      const tag = mode === "stated Japanese" ? "Japanese." : mode === "mixed label" ? "DUAL.Latino." :
        mode === "multi audio" ? "Multi.Audio." : mode === "VOSTFR" ? "VOSTFR." :
        ["English signed twice", "other team labelled", "change preferred words"].includes(mode) ? "English." : "";
      const item = drawerRow(episodeAt(season, n), tag);
      let file = item.behaviorHints.filename;
      if (mode === "MKV HEVC") file = file.replace("x264", "HEVC").replace(".mp4", ".mkv");
      if (mode === "EAC3 Atmos") file = file.replace("x264", "H.265.EAC3.DDP5.1.Atmos");
      if (mode === "different container" && n === 2) file = file.replace(".mp4", ".mkv");
      if (mode === "matching translated series") file = file.replace("Harbour", "Money.Heist");
      if (mode === "year and country") file = file.replace("Harbour", "Harbour.US.2014");
      if (mode === "language-like words") file = file.replace("2160p", "Let.It.Go.Ben.Da.Vinci.The.Pack.2160p");
      if (mode === "numbered title") file = file.replace("2160p", "24.Hours.2160p");
      if (mode === "1088 coded height" || mode === "SD" || mode === "no quality tag") {
        item.name = "[RD+]";
        file = file.replace("2160p.", mode === "1088 coded height" ? "1080p." : mode === "SD" ? "480p." : "");
      }
      if (mode === "1x02") file = file.replace("S01E", "1x");
      if (mode === "absolute") file = file.replace(".S01E", " - ");
      if (mode === "WEBRip" && n === 2) file = file.replace("WEB-DL", "WEBRip");
      if (mode === "other team labelled" && n === 2) file = file.replace("-Crew", "-B");
      if (mode === "missing extension") file = file.replace(".mp4", "");
      item.behaviorHints.filename = file;
      const origin = mode === "same local server" ? "http://192.168.1.5:3000" : mode === "port and signing fields" ?
        "https://media.invalid:8443" : mode === "other CDN" && n === 2 ? "https://sgp2.media.invalid" : "https://media.invalid";
      item.url = origin + (mode === "resolver path" ? "/resolve/provider/file/" : "/media/") +
        (mode === "opaque link" ? "item-" + n : encodeURIComponent(file));
      if (mode === "port and signing fields") item.url += "?key=ab12&d=56";
      if (mode === "release title") item.title = file.slice(0, -4) + "\n3.1 GB";
      if (mode === "episode description") item.description = "Harbour S01E0" + n;
      if (mode === "mixed flags") item.description = "Multi Audio / 🇬🇧 / 🇫🇷";
      if (mode === "subtitles only") item.description = "Subs: FR";
      if (mode === "extra display field") item.tag = "HD";
      if (mode === "cached hash") item.infoHash = String(n).repeat(40);
      if (mode === "unlabelled route name") delete item.behaviorHints.filename;
      if (mode === "matching per-file release") item.behaviorHints.bingeGroup = "torrentio|" + String(n).repeat(40);
      if (mode === "matching named release") delete item.behaviorHints.bingeGroup;
      return item;
    };
    const from = make(1), next = make(2);
    const rows = [next];
    if (mode === "English signed twice") rows.push({ ...next, url: next.url + "?sig=abcd", title: "3.2 GB" });
    if (mode === "single foreign last") rows.unshift(releaseMember(2, "French."));
    const f = fixture(id => id.endsWith(":1") ? [addon("a", from, ...(mode === "watched duplicate" ? [{ ...from, title: "3.2 GB" }] : []))] :
      [{ ...addon("a", ...rows), incompleteIdentity: mode === "bad sibling" },
        ...(mode === "other provider duplicates" ? [addon("b", { ...next })] : [])]);
    f.meta = async () => ({ ...series, videos: [episodeAt(season, 1), episodeAt(season, 2)] });
    await openDetail(newHost(), [], "series", series.id);
    await action("open-episode", { videoId: `tt7:${season}:1` }); await flush();
    await action("play-best");
    const start = f.played[0].options;
    const [width, height] = mode === "1088 coded height" ? [1920, 1088] : mode === "SD" ? [854, 480] : [3840, 2160];
    start.onSourceOutcome(from.url, mode === "deferred dimensions" ? { kind: "played" } : { kind: "played", width, height },
      { language: mode === "heard Japanese" ? "ja" : "", current: () => true });
    if (mode === "deferred dimensions") start.continuity.measured(width, height);
    if (mode === "change preferred words") globalThis.detailSettings.preferKeywords = "quality";
    start.onPrepareNextEpisode(); await flush();
    const offer = await start.onPreloadNextEpisode();
    const deferredMedia = ["cached hash", "same local server", "port and signing fields", "opaque link",
      "resolver path", "missing extension"].includes(mode);
    assert.equal(offer?.url, deferredMedia ? undefined : next.url);
    start.onNextEpisode(); await flush();
    assert.equal(f.played[1]?.url, next.url);
    assert.equal(f.played[1].options.continuity.minimumHeight, height);
    if (mode.endsWith("Japanese")) assert.equal(f.played[1].options.continuity.language, "ja");
    assert.deepEqual(f.refreshes, []);
  });
}

for (const mode of ["ready", "empty", "other episode", "other release", "other add-on", "expired", "changed", "invalid time"]) {
  test("Retry this episode requests the same episode once after an early end (" + mode + ")", async t => {
    const from = releaseMember(3), fresh = releaseMember(mode === "other episode" ? 2 : 3, "V1.",
      { release: mode === "other release" ? "other" : "edition" });
    if (mode === "expired") fresh.url += "?expires=1000000000";
    const reply = deferred();
    const f = fixture(() => f.refreshes.length ? reply.promise : [addon("a", from)]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 3);
    const start = episodeFrame(f);
    assert.equal(start.onRetryEpisode(mode === "invalid time" ? NaN : 2675), mode !== "invalid time");
    if (mode === "changed") ++f.account;
    reply.resolve([addon(mode === "other add-on" ? "b" : "a", ...(mode === "empty" ? [] : [fresh]))]);
    await flush();
    assert.deepEqual(f.refreshes, mode === "invalid time" ? [] : ["tt7:1:3"]);
    assert.equal(f.played[1]?.url, mode === "ready" ? fresh.url : undefined);
    if (mode === "ready") {
      assert.equal(f.played[1].options.item.resumeId, "tt7:1:3");
      assert.equal(f.played[1].options.continuity.requiredStart, 2665);
      assert.equal(f.played[1].options.continuity.automatic(), true);
      assert.equal(f.played[1].options.continuity.episodeSiblings, true);
    } else if (mode !== "changed" && mode !== "invalid time") {
      assert.equal(f.closed, 1);
      assert.ok(currentHost.querySelector('[data-action="refresh-sources"]'));
    }
  });
}

for (const mode of ["alternate track", "no matching language", "same service", "duplicate signature", "nine limit", "retry opt out"]) {
  test("an episode handoff ranks the current track and plays only accepted siblings (" + mode + ")", async t => {
    const from = releaseMember(1);
    const first = releaseMember(2, "V1."), second = releaseMember(2, mode === "alternate track" ? "Japanese.V2." : "V2.");
    const wrong = releaseMember(2, "French."), later = releaseMember(3);
    if (mode === "same service") first.name = "[TB+] 4K";
    if (mode === "duplicate signature") second.url = first.url + "?sig=other";
    const rows = mode === "nine limit" ? Array.from({ length: 16 }, (_, n) => releaseMember(2, "V" + n + ".")) :
      mode === "no matching language" ? [] : [first, second];
    const f = fixture(id => id.endsWith(":1") ? [addon("a", from)] : id.endsWith(":2") ?
      [addon("a", wrong, ...rows, later), addon("b", releaseMember(2, "English."))] : [addon("a", later)]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = f.played[0].options;
    let language = "en";
    start.onSourceOutcome(from.url, { kind: "played", width: 3840, height: 2160 }, {
      get language() { return language; }, current: () => true,
    });
    if (mode === "retry opt out") {
      const { badSourceAutoRetrySetting } = await import("./badSourceAutoRetry.ts");
      const { activeProfile } = await import("./profiles.ts");
      const active = activeProfile(), setting = () => badSourceAutoRetrySetting(active.id, active.nativeBinding);
      assert.ok(setting().toggle());
      t.after(() => { if (setting()?.enabled === false) setting().toggle(); });
    }
    start.onPrepareNextEpisode(); await flush();
    if (mode === "alternate track") language = "ja";
    start.onNextEpisode(); await flush();
    const next = f.played[1];
    const expected = ["alternate track", "same service"].includes(mode) ? [second, first] :
      rows.slice(0, ["duplicate signature", "retry opt out"].includes(mode) ? 1 : 9);
    if (expected.length < 9 && mode !== "retry opt out") expected.push(wrong);
    assert.deepEqual(next.options.fallbacks, expected.map(row => row.url));
    assert.equal(next.options.continuity.language, language);
    if (mode === "same service") {
      next.options.onSourceOutcome(second.url, { kind: "failed", code: 4 });
      next.options.onSourceOutcome(first.url, { kind: "played", width: 3840, height: 2160 }, { language, current: () => true });
      next.options.onNextEpisode("eof"); await flush();
      assert.equal(f.played[2]?.url, later.url, "the sibling that played can anchor the next transition");
    }
  });
}

for (const mode of ["downgrade", "new local network", "cross local network", "credentials", "proxy header",
  "redirect", "forwarded path", "different filename", "bad query", "wrong season", "different title", "wrong number",
  "multi episode", "sample", "trailer", "archive", "protected", "live", "per file different team", "unverified group",
  "lower route", "lower file", "reused hash", "retired file"]) {
  test("a matching group cannot override positive evidence against a file (" + mode + ")", async t => {
    const from = releaseMember(1), next = releaseMember(2);
    if (mode === "downgrade") next.url = next.url.replace("https:", "http:");
    if (mode === "new local network") next.url = next.url.replace("media.invalid", "192.168.1.8");
    if (mode === "cross local network") {
      from.url = from.url.replace("media.invalid", "192.168.1.7");
      next.url = next.url.replace("media.invalid", "192.168.1.8");
    }
    if (mode === "credentials") next.url = next.url.replace("media.invalid", "viewer@media.invalid");
    if (mode === "proxy header") next.behaviorHints.proxyHeaders = { request: { Referer: "https://other.invalid" } };
    if (mode === "redirect") next.url += "?target=https%3A%2F%2Fother.invalid%2Fmovie";
    if (mode === "forwarded path") next.url = next.url.replace("/media/", "/proxy/https://other.invalid/");
    if (mode === "different filename") next.url = "https://media.invalid/media/A.Different.Movie.2160p.mp4";
    if (mode === "bad query") next.url += "?key=abc&file=another.mp4";
    if (mode === "wrong season") next.description = "Harbour S02E02";
    if (mode === "different title") next.title = "Another.Show.S01E02";
    if (mode === "wrong number") next.title = "Harbour 1x03";
    if (mode === "multi episode") next.description = "Harbour S01E02-03";
    if (mode === "sample") next.name += " sample";
    if (mode === "trailer") next.title = "Trailer";
    if (mode === "archive") next.rarUrls = ["https://media.invalid/sample.rar"];
    if (mode === "protected") next.licenseUrl = "https://media.invalid/license";
    if (mode === "live") next.isLive = true;
    if (mode === "per file different team") {
      from.behaviorHints.bingeGroup = "torrentio|" + "a".repeat(40);
      next.behaviorHints.bingeGroup = "torrentio|" + "b".repeat(40);
      next.behaviorHints.filename = next.behaviorHints.filename.replace("Crew", "Other");
      next.url = next.url.replace("Crew", "Other");
    }
    if (mode === "unverified group") {
      delete next.behaviorHints.bingeGroup;
      next.behaviorHints.filename = next.behaviorHints.filename.replace(".WEB-DL.", ".");
      next.url = next.url.replace(".WEB-DL.", ".");
    }
    if (mode === "lower route") next.url = next.url.replace("2160p", "720p");
    if (mode === "lower file") next.behaviorHints.filename = next.behaviorHints.filename.replace("2160p", "720p");
    if (mode === "reused hash") next.behaviorHints.videoHash = from.behaviorHints.videoHash = "abcd1234abcd1234";
    const f = fixture(id => [addon("a", id.endsWith(":1") ? from : next)]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    if (mode === "retired file") from.behaviorHints.proxyHeaders = { request: {} };
    start.onPrepareNextEpisode(); await flush();
    assert.equal(await start.onPreloadNextEpisode(), null);
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played.length, 1);
  });
}

for (const [mode, accepts] of [["same release", true], ["My audio", true], ["no group", false], ["changed group", false],
  ["another provider", false], ["explicit conflict", false], ["raw torrent", false], ["earlier URL", false]]) {
  test("an exact episode reply with an opaque URL and no file hint (" + mode + ")", async t => {
    globalThis.detailSettings = { preferredAudioOnly: mode === "My audio" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    const first = { url: "https://media.invalid/file/a1b", name: "2160p", behaviorHints: { bingeGroup: "edition" } };
    const next = { url: "https://media.invalid/file/c3d", name: "2160p", behaviorHints: { bingeGroup: "edition" } };
    if (mode === "no group") { delete first.behaviorHints.bingeGroup; delete next.behaviorHints.bingeGroup; }
    if (mode === "changed group") next.behaviorHints.bingeGroup = "other";
    if (mode === "explicit conflict") next.title = "Harbour.S01E03.mp4";
    if (mode === "raw torrent") { delete next.url; next.infoHash = "a".repeat(40); }
    if (mode === "earlier URL") next.url = first.url + "?signature=renew";
    const f = fixture(id => id.endsWith(":1") ? [addon("a", first)] : [addon(mode === "another provider" ? "b" : "a", next)]);
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    start.onPrepareNextEpisode(); await flush();
    const offer = await start.onPreloadNextEpisode();
    assert.equal(offer, null, "an opaque link is opened only on the actual advance");
    start.onNextEpisode(); await flush();
    assert.equal(f.played.length, accepts ? 2 : 1);
    if (accepts) assert.deepEqual(f.refreshes, []);
  });
}

for (const mode of ["changed viewer", "removed installation", "hidden", "changed file", "reread policy"]) {
  test("a sibling switch rechecks the requested episode and installation (" + mode + ")", async t => {
    const from = releaseMember(1), a = releaseMember(2, "V0."), b = releaseMember(2, "V1.");
    t.after(() => { globalThis.detailSettings = {}; });
    const f = await openNews(t, id => [addon(newsBase, ...(id.endsWith(":1") ? [from] : [a, b]))]);
    const start = episodeFrame(f);
    start.onNextEpisode(); await flush();
    const next = f.played[1].options;
    assert.equal(next.continuity.automatic(), true);
    assert.equal(next.badSourceAutoRetry(), true);
    if (mode === "changed viewer") f.account++;
    if (mode === "removed installation") f.installed = [];
    if (mode === "hidden") globalThis.detailSettings = { hideWords: "V1" };
    if (mode === "changed file") b.behaviorHints.filename = "Harbour.S01E03.mp4";
    if (mode === "reread policy") f.checksRetired = true;
    assert.equal(next.badSourceAutoRetry(), false);
    assert.equal(next.continuity.automatic(), false);
  });
}

for (const mode of ["resolve", "playback", "encoded playback", "configured", "play", "redirect", "proxy", "opaque cached", "key"]) {
  test("preparing a listing defers a potentially resolving link until Play (" + mode + ")", async t => {
    const first = releaseMember(1), next = releaseMember(2, "English.");
    const path = mode === "encoded playback" ? "%70layback/1" : mode === "configured" ? "settings/playback/rd" : mode;
    if (mode === "key") next.url += "?apikey=test";
    else if (mode === "opaque cached") next.url = "https://media.invalid/opaque-2";
    else next.url = next.url.replace("/media/", "/" + path + "/");
    const f = fixture(id => [addon("a", id.endsWith(":1") ? first : next)]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    start.onPrepareNextEpisode(); await flush();
    assert.equal(await start.onPreloadNextEpisode(), null);
    assert.equal(f.calls("tt7:1:2"), 1);
    assert.equal(f.played.length, 1);
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played[1]?.url, next.url);
    assert.equal(f.calls("tt7:1:2"), 1);
  });
}

for (const mode of ["S01.E03", "S01EP03", "different series", "download", "split path", "1080p60", "local torrent"]) {
  test("an English label cannot outrank a verified sibling with contradictory evidence (" + mode + ")", async t => {
    const first = releaseMember(1), good = releaseMember(2, "V2."), bad = releaseMember(2, "English.");
    let file = bad.behaviorHints.filename;
    if (mode === "S01.E03" || mode === "S01EP03") file = file.replace("S01E02", mode);
    if (mode === "different series") file = file.replace("Harbour", "Other.Show");
    if (mode === "download") bad.name = "[RD download] 4K";
    if (mode === "1080p60") { file = file.replace("2160p", "1080p60"); bad.name = "[RD+]"; }
    bad.url = bad.url.replace(bad.behaviorHints.filename, file);
    bad.behaviorHints.filename = file;
    if (mode === "split path") bad.url = "https://media.invalid/x/S01/E03.mkv";
    if (mode === "local torrent") bad.url = "http://127.0.0.1:11470/" + "c".repeat(40) + "/0";
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [first] : [bad, good]))]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    start.onPrepareNextEpisode(); await flush();
    start.onNextEpisode(); await flush();
    assert.equal(f.played[1]?.url, good.url);
    assert.deepEqual(f.played[1].options.fallbacks, [good.url]);
  });
}

for (const mode of ["2160p.iT.WEB-DL", "2160p.WEB-DL.SUBFRENCH", "2160p.WEB-DL.German.Subbed",
  "2160p.BluRay.with.French.Commentary", "text only", "extension omitted", "alternate spelling"]) {
  test("Technical tags and alternate spellings keep the correct file with My audio enabled (" + mode + ")", async t => {
    globalThis.detailSettings = { preferredAudioOnly: true };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    const from = releaseMember(1), next = releaseMember(2);
    if (mode.startsWith("2160p.")) {
      for (const row of [from, next]) {
        row.behaviorHints.filename = row.behaviorHints.filename.replace("2160p.WEB-DL", mode);
        row.url = row.url.replace("2160p.WEB-DL", mode);
      }
    } else if (mode === "text only") {
      next.description = next.behaviorHints.filename;
      delete next.behaviorHints.filename;
      next.url = "https://media.invalid/d/abc2.mkv";
    } else if (mode === "extension omitted") next.behaviorHints.filename = next.behaviorHints.filename.slice(0, -4);
    else next.behaviorHints.filename = "Harbour S01E02 (2160p WEB-DL x264 Crew).mp4";
    const f = fixture(id => [addon("a", id.endsWith(":1") ? from : next)]);
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played[1]?.url, next.url);
    assert.equal(f.played[1]?.options.continuity.language, "en");
  });
}

for (const mode of ["edge folders", "LAN name", "configured opaque", "encoded filename", "renewed token"]) {
  test("changing the delivery spelling preserves the watched file without an early action (" + mode + ")", async t => {
    const file = n => {
      const row = releaseMember(n);
      const name = row.behaviorHints.filename;
      if (mode === "edge folders") row.url = "https://edge.invalid:9917/file-" + n + "/chunk/" + name;
      if (mode === "LAN name") row.url = "http://screen-room.local:8099/content/" + n + "/" + name;
      if (mode === "configured opaque") row.url = "https://provider.invalid/config/v2/pick/media-" + n + "?access_key=a" + n;
      if (mode === "encoded filename") row.url = "https://edge.invalid/" + encodeURIComponent(name.replaceAll(".", " ").replace(" mp4", ".mp4"));
      if (mode === "renewed token") row.url += "?token=abc" + n;
      return row;
    };
    const next = file(2);
    const rows = mode === "renewed token" ? [next, { ...next, url: next.url.replace("abc", "renewed"), title: "3.15 GB" }] : [next];
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [file(1)] : rows))]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    start.onPrepareNextEpisode(); await flush();
    const offer = await start.onPreloadNextEpisode();
    if (mode === "LAN name" || mode === "configured opaque") assert.equal(offer, null);
    start.onNextEpisode(); await flush();
    assert.equal(f.played[1]?.url, next.url);
    assert.deepEqual(f.played[1].options.fallbacks, [next.url]);
    assert.deepEqual(f.refreshes, []);
  });
}

function labelledMember(shape, n) {
  const item = releaseMember(n, "English.");
  if (shape === "EA") item.description = "4K Ultra HD, HDR10";
  if (shape === "EB") item.description = "2160p, HD Audio 7.1";
  if (shape === "EC") item.description = "4K | DTS:X HD MA";
  if (shape === "ED") item.url = item.url.replace("/media/", "/d/3f2a91bc-e123-4c1d-9a7e-0b1c2d3e4f5" + n + "/");
  if (shape === "EE") item.description = "S01E0" + n + " (E1" + n + ")";
  if (shape === "EF" || shape === "EG") {
    item.description = shape === "EF" ? item.behaviorHints.filename : "2160p WEB-DL English";
    item.url = "https://media.invalid/d/abc" + n + ".mkv";
    item.behaviorHints = { bingeGroup: "edition" };
  }
  return item;
}

for (const shape of ["EA", "EB", "EC", "ED", "EE", "EF", "EG"]) {
  for (const mode of ["automatic", "drawer", "My audio"]) {
    test("the installed release keeps a scoped labelled reply (" + shape + ", " + mode + ")", async t => {
      globalThis.detailSettings = { preferredAudioOnly: mode === "My audio" };
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      const first = labelledMember(shape, 1), next = labelledMember(shape, 2);
      const f = fixture(id => [addon("a", id.endsWith(":1") ? first : next)]);
      await watchEpisode(newHost(), 1);
      const start = episodeFrame(f);
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else {
        start.onPrepareNextEpisode(); await flush();
        start.onNextEpisode("eof");
      }
      await flush();
      assert.equal(f.played[1]?.url, next.url);
      assert.equal(f.played[1]?.options.item.resumeId, "tt7:1:2");
      assert.deepEqual(f.refreshes, []);
    });
  }
}

for (const claim of ["S01E02-E03", "S01E02E03", "S01E02 (S01E03)", "S01E02\nE03", "S01E03 (E02)", "E03v2",
  "Other.S01E02.2160p.English.mkv", "720p Ultra HD", "720p, HD Audio 7.1", "720p | DTS:X HD MA", "HD", "Full HD", "SD"]) {
  test("contrary evidence still disqualifies a scoped reply (" + claim.replaceAll("\n", " / ") + ")", async t => {
    const from = labelledMember("EF", 1), next = labelledMember("EF", 2), bad = labelledMember("EG", 3);
    bad.description = claim;
    if (["HD", "Full HD", "SD"].includes(claim)) bad.name = "[RD+]";
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [from] : [bad, next]))]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    episodeFrame(f).onNextEpisode(); await flush();
    assert.equal(f.played[1]?.url, next.url);
    assert.deepEqual(f.played[1].options.fallbacks, [next.url]);
  });
}

for (const route of ["news.invalid/realdebrid/key/hash/null/0", "news.invalid/stremio/store/cfg/_/strem",
  "news.invalid/streaming_provider", "news.invalid:9543/dl/cfg", "news.invalid/rd", "other.invalid/something-new",
  "cdn.invalid/personal-config/something", "cdn.invalid/%70ersonal-config/something", "cdn.invalid/query-config",
  "cdn.invalid/normal", "cdn.invalid/mirror", "cdn.invalid/compound", "cdn.invalid/parameter"]) {
  test("the installed host and its configuration stay untouched until Play (" + route + ")", async t => {
    const base = "https://news.invalid/personal-config/manifest.json";
    const first = releaseMember(1), next = releaseMember(2);
    next.url = "https://" + route + "/" + next.behaviorHints.filename;
    if (route === "cdn.invalid/mirror") next.url += "?cfg=personal-config";
    if (route === "cdn.invalid/compound") next.url += "?cfg=other%2Fpersonal-config%2Fname";
    if (route === "cdn.invalid/parameter") next.url += "?personal-config=1";
    const f = await openNews(t, id => [addon(base, id.endsWith(":1") ? first : next)],
      [base, otherBase, "https://unrelated.invalid/manifest.json?access=query-config"]);
    const start = episodeFrame(f);
    start.onPrepareNextEpisode(); await flush();
    const offer = await start.onPreloadNextEpisode();
    if (route === "cdn.invalid/normal") assert.equal(offer?.url, next.url);
    else assert.equal(offer, null);
    assert.equal(f.played.length, 1);
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played[1]?.url, next.url);
    assert.equal(f.calls("tt7:1:2"), 1);
  });
}

for (const mode of ["Next", "Previous", "drawer", "failed opening", "lower", "other release", "changed selection",
  "audio changed", "expired owner", "changed settings", "automatic", "preload"]) {
  test("an explicit press while a sibling opens keeps the last measured release (" + mode + ")", async t => {
    const played = releaseMember(1), opening = releaseMember(2, "V1."), mirror = releaseMember(2, "V2.");
    const target = mode === "Previous" ? played : releaseMember(3, "", mode === "lower"
      ? { height:"720p.", label:"[RD+] 720p" } : mode === "other release" ? { release:"other" } : undefined);
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [played] : id.endsWith(":2") ? [opening, mirror] : [target]))]);
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    await watchEpisode(newHost(), 1);
    episodeFrame(f).onNextEpisode("eof"); await flush();
    const start = f.played[1].options;
    if (mode === "failed opening") start.onSourceOutcome(opening.url, { kind:"failed", code:2 });
    if (mode === "audio changed") start.continuity.audioChanged();
    if (mode === "expired owner") ++f.account;
    if (mode === "changed settings") globalThis.detailSettings = { hideWords:"Harbour" };
    if (mode === "changed selection") opening.behaviorHints.filename = "Other.S01E02.2160p.mkv";
    if (mode === "Previous") start.browse.play(start.browse.previous());
    else if (mode === "drawer") start.browse.play(start.browse.episodes()[2]);
    else if (mode === "preload") assert.equal(await start.onPreloadNextEpisode(), null);
    else start.onNextEpisode(mode === "automatic" ? "eof" : undefined);
    await flush();
    const allowed = ["Next", "Previous", "drawer", "failed opening"].includes(mode);
    assert.equal(f.played[2]?.url, allowed ? target.url : undefined);
    if (allowed) assert.equal(f.played[2].options.continuity.minimumHeight, 2160);
  });
}

for (const [field, cap] of [["maxQuality",720], ["maxFileSizeGB",1]]) {
  test("only the running file can reopen when limits change mid-play (" + field + ")", async t => {
    const from = releaseMember(1), active = releaseMember(2, "V1."), other = releaseMember(2, "V2.");
    const f = await openNews(t, id => id.endsWith(":1") ? [addon(newsBase, from)] : id.endsWith(":3")
      ? [addon(newsBase, releaseMember(3))] : f.refreshes.length ? [{...addon(newsBase),issue:"HTTP 503"}] : [addon(newsBase, active, other)]);
    t.after(() => { globalThis.detailSettings = {}; });
    episodeFrame(f).onNextEpisode("eof"); await flush();
    const play = episodeFrame(f, 1, "en");
    assert.equal(f.played[1].url, active.url);
    const held = play.recoveryForEpisode(active.url);
    assert.equal(held.current(),true);
    globalThis.detailSettings = { [field]:cap };
    assert.equal(play.badSourceAutoRetry(),true);
    assert.equal(held.current(),true);
    assert.equal(play.recoveryForEpisode(other.url).current(),false);
    assert.equal(await held.next(2160,new AbortController().signal,()=>true),null);
    assert.equal(held.reopen(active.url),true);
    globalThis.detailSettings.hideWords = "Harbour";
    assert.equal(held.current(), false);
    globalThis.detailSettings = { [field]:cap };
    f.account++;
    assert.equal(held.current(),false);
  });
}

for (const mode of ["first", "second", "wrong sibling", "wrong show", "direct only", "new size limit", "lost viewer", "expired", "duplicate"]) {
  test("a guarded episode can renew a signed sibling once (" + mode + ")", async t => {
    const from = releaseMember(1), first = releaseMember(2, "V1."), second = releaseMember(2, "V2."), third = releaseMember(3);
    const original = mode === "first" ? first : second;
    first.url += "?token=old1"; second.url += "?token=old2";
    const fresh = structuredClone(mode === "wrong sibling" ? first : original);
    fresh.url = fresh.url.replace(/old\d$/, "renewed");
    if (mode === "wrong show") fresh.description = "Other.S01E02.2160p.WEB-DL.x264-Crew.mkv";
    if (mode === "expired") fresh.url += "&expires=1000000000";
    const pending = deferred();
    const f = await openNews(t, id => id.endsWith(":1") ? [addon(newsBase, from)] : id.endsWith(":3")
      ? [addon(newsBase, third)] : f.refreshes.length ? pending.promise : [addon(newsBase, first, second)]);
    t.after(() => { globalThis.detailSettings = {}; });
    episodeFrame(f).onNextEpisode("eof"); await flush();
    const options = f.played[1].options;
    assert.deepEqual(options.fallbacks, [first.url, second.url]);
    const owned = options.recoveryForEpisode(original.url);
    assert.ok(owned);
    assert.equal(options.recoveryForEpisode(original.url), owned);
    assert.equal(options.recoveryForEpisode(from.url), undefined);
    assert.equal(options.recoveryForEpisode("https://unlisted.invalid/no.mp4"), undefined);
    const next = () => owned.next(2160, new AbortController().signal, () => true);
    const request = next();
    if (mode === "lost viewer") f.account++;
    if (mode === "direct only") globalThis.detailSettings = { directLinksOnly:true };
    if (mode === "new size limit") globalThis.detailSettings = { maxFileSizeGB:1 };
    pending.resolve([addon(newsBase, fresh, ...(mode === "duplicate" ? [{...fresh, url:fresh.url + "&sig=another"}] : []))]);
    // A direct file still qualifies under Direct only. A 3 GB copy never fits a new 1 GB limit.
    const success = ["first", "second", "direct only"].includes(mode);
    assert.equal(await request, success ? fresh.url : null);
    assert.equal(await next(), null);
    assert.deepEqual(f.providers, [[newsBase]]);
    if (success) {
      assert.equal(options.recoveryForEpisode(fresh.url), owned);
      assert.equal(options.sourceFacts.get(fresh.url).resolution, 2160);
      options.onSourceOutcome(fresh.url, {kind:"played", width:3840, height:2160}, {language:"en", current:() => true});
      options.onNextEpisode("eof"); await flush();
      assert.equal(f.played[2]?.url, third.url);
    }
  });
}

function installedReply(shape, from) {
  const entry = releaseMember(2);
  const file = entry.behaviorHints.filename;
  const cdn = "https://cdn.invalid/";
  const opaque = "https://addon.invalid/play/abcA";
  const wrong = file.replace("E02", "E03");
  entry.url = cdn + "d/A1/" + file;
  const second = structuredClone(entry);
  second.url = cdn + "d/B2/" + file;
  switch (shape) {
    case "GA": second.name = "[TB+] 4K"; return [entry, second];
    case "GB": second.url = second.url.replace("cdn.invalid", "second.invalid"); return [entry, second];
    case "GC": second.behaviorHints.videoSize = 3_100_000_000; return [entry, second];
    case "GE": entry.url += "?download"; break;
    case "GF": entry.url += "?name=&key=abc"; break;
    case "GG": entry.url = "https://addon.invalid/play/98765432"; break;
    case "GH": entry.url = "https://addon.invalid/resolve/abc/" + file.slice(0, -4); break;
    case "GK": {
      delete entry.behaviorHints.filename;
      entry.url = opaque;
      return [entry, { ...entry, url:opaque + "B" }];
    }
    case "GL": entry.url = opaque + "/"; break;
    case "GM": entry.url = cdn + "d/A1?name=Harbour%20S01E02.mp4"; break;
    case "GN": entry.url = cdn + "Harbour.S01.2160p.WEB-DL.x264-Crew/" + file; break;
    case "GO": entry.url = opaque; entry.description = "Harbour.S01.COMPLETE.2160p.WEB-DL.x264-Crew\n" + file; break;
    case "storage": entry.url = cdn + "s01/e9f3/" + file; break;
    case "WA": case "WB": case "WC": case "WD": case "WE": case "WM":
      delete entry.behaviorHints.filename;
      entry.url = opaque;
      if (shape === "WD") entry.name = "[RD download] 4K";
      entry.description = { WA:"Harbour S01E03 2160p", WB:"Other Show S01E02 2160p",
        WC:"WEB-DL 1080p", WE:"2160p WEB-DL French", WM:wrong }[shape];
      break;
    case "WF": entry.url = "https://addon.invalid/resolve/abc/3?token=1"; break;
    case "WG": entry.url = cdn + "Harbour.S01E03.2160p/a/b/video.mkv"; break;
    case "WH": entry.url = cdn + "x/S01E02/E03.mkv"; break;
    case "WI": entry.url = cdn + "x/sample.mkv"; break;
    case "WJ": entry.url = cdn + "x/" + file + ".zip"; break;
    case "WK": entry.url = from.url; break;
    case "WL": entry.url = cdn + "d/A1/" + wrong; break;
    case "WN": entry.url = cdn + "x/x.mp4"; entry.behaviorHints.filename = file.replace("x264", "French.Dubbed.x264"); break;
    case "WO": entry.url = cdn + "x/x.mp4"; entry.behaviorHints.filename = file.replace("E02", "E02E03"); break;
    case "WP": entry.url = cdn + "Harbour/Season%202/02.mp4"; entry.behaviorHints.filename = "02.mp4"; break;
    case "WQ": entry.url = cdn + "x/x.mp4"; entry.behaviorHints.filename = file.replace("2160p", "720p"); break;
    case "WR": entry.url = "https://addon.invalid/go?url=" + encodeURIComponent(cdn + wrong); break;
    case "WS": entry.url = "https://proxy.invalid/proxy/stream?d=" + encodeURIComponent(cdn + wrong) + "&api_password=abc"; break;
    default: assert.fail(shape);
  }
  return [entry];
}

for (const shape of ["GA", "GB", "GC", "GE", "GF", "GG", "GH", "GK", "GL", "GM", "GN", "GO", "storage",
  ..."ABCDEFGHIJKLMNOPQRS".split("").map(letter => "W" + letter)]) {
  for (const mode of ["Next", "drawer", "My audio"]) {
    test("a scoped release reply obeys episode and file evidence (" + shape + ", " + mode + ")", async t => {
      globalThis.detailSettings = { preferredAudioOnly: mode === "My audio" };
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      const first = releaseMember(1), matches = installedReply(shape, first);
      const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [first] : matches))]);
      await watchEpisode(newHost(), 1);
      const start = episodeFrame(f);
      const blocked = shape.startsWith("W") && (mode === "My audio" || !["WE","WN"].includes(shape));
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else {
        start.onPrepareNextEpisode(); await flush();
        if (blocked) assert.equal(await start.onPreloadNextEpisode(), null);
        start.onNextEpisode("eof");
      }
      await flush();
      assert.equal(f.played[1]?.url, blocked ? undefined : matches[0].url);
      if (!blocked) {
        assert.deepEqual(f.played[1].options.fallbacks, matches.map(item => item.url));
        assert.deepEqual(f.refreshes, []);
      }
    });
  }
}

for (const mode of ["Next", "drawer", "My audio"]) for (const shape of ["GD", "GI", "GP", "GQ", "GR", "GS", "FF"]) {
  test("installed reply diversity keeps the selected episode (" + shape + ", " + mode + ")", async t => {
    globalThis.detailSettings = { preferredAudioOnly: mode === "My audio" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    const source = (n, server) => {
      const row = releaseMember(n);
      const cdn = "cdn" + (2 * n + 1) + ".invalid/d/A" + n + "/" + row.behaviorHints.filename;
      if (shape === "GI") row.url = "http://" + cdn;
      else if (shape === "GD") row.url = proxy(n);
      else if (shape === "FF") Object.assign(row, { infoHash: (n === 1 ? "a" : "b").repeat(40), fileIdx: 0 });
      else {
        row.url = "https://addon.invalid/play/abc" + server;
        row.behaviorHints = { bingeGroup: "edition" };
        row.name = "Server 4K";
        if (shape === "GR" || shape === "GS") row.description = "Harbour S01E0" + (shape === "GS" && n === 2 ? 3 : n) + " 2160p";
      }
      return row;
    };
    const incoming = [source(2, "A")];
    if (["GQ", "GR", "GS"].includes(shape)) incoming.push(source(2, "B"));
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [source(1, "0")] : incoming))]);
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      start.onPrepareNextEpisode(); await flush();
      assert.equal(await start.onPreloadNextEpisode(), null);
      start.onNextEpisode("eof");
    }
    await flush();
    assert.equal(f.played[1]?.url, shape !== "GS" ? incoming[0].url : undefined);
    if (shape !== "GS") assert.deepEqual(f.played[1].options.fallbacks, incoming.map(row => row.url));
  });
}

function proxy(n, path = "d/A" + n + "/" + releaseMember(n).behaviorHints.filename) {
  return "https://proxy.invalid/proxy/stream?d=" + encodeURIComponent("https://cdn.invalid/" + path) + "&api_password=abc";
}

function reviewFile(file, path, extra) {
  const entry = releaseMember(1);
  entry.behaviorHints.filename = file;
  entry.url = "https://media.invalid/" + (path ?? "d/A/" + encodeURIComponent(file));
  return Object.assign(entry, extra);
}
const reviewTail = "2160p.WEB-DL.HEVC-Group.mkv";
const reviewName = n => "Harbour.S01E0" + n + "." + reviewTail;
for (const field of ["filename","title","description"]) for (const path of ["Watch","EOF","Next","drawer","labelled","title","series"]) {
  test("a lone numbered bonus stays in Sources unless the catalogue confirms the title (" + field + ", " + path + ")", async t => {
    const current = reviewFile(reviewName(1));
    const candidate = reviewFile(field === "filename" ? reviewName(2).replace("2160p","(Behind.the.Scenes).2160p") : reviewName(2));
    if (field !== "filename") candidate[field] = "Harbour S01E02 Behind the Scenes";
    current.name = candidate.name = "[RD+] 2160p English";
    const f = fixture(id => [addon("a", id.endsWith(":1") ? current : candidate)]);
    if (path === "series") {
      for (const item of [current,candidate]) {
        item.behaviorHints.filename = item.behaviorHints.filename.replace("Harbour","Behind.the.Scenes");
        item.url = item.url.replace("Harbour","Behind.the.Scenes");
      }
      if (field !== "filename") candidate[field] = "Behind the Scenes S01E02 Behind the Scenes";
      f.meta = async () => ({ ...series, name:"Behind the Scenes" });
    }
    if (path === "title") f.meta = async () => ({ ...series, videos:series.videos.map(v =>
      v.episode === 2 ? {...v, title:"Behind the Scenes"} : v) });
    if (path === "labelled") globalThis.detailLocal = { hideUnknownAudio:true };
    t.after(() => { globalThis.detailLocal = {}; closeDetail(); });
    const host = newHost();
    if (path === "Watch") {
      await watchEpisode(host,2);
      assert.equal(f.played.length,0);
      await action("toggle-sources"); await flush();
      const choice = host.querySelector('[data-action="play-stream"][data-base="a"][data-index="0"]');
      assert.ok(choice);
      await handleDetailClick(choice); await flush();
      assert.equal(f.played[0]?.url,candidate.url);
      return;
    }
    await watchEpisode(host,1);
    const start = episodeFrame(f,0,"en");
    if (path === "drawer") start.browse.play(start.browse.episodes()[1]);
    else if (path === "Next") start.onNextEpisode();
    else {
      start.onPrepareNextEpisode(); await flush();
      if (path !== "title") assert.equal(await start.onPreloadNextEpisode(),null);
      start.onNextEpisode("eof");
    }
    await flush();
    assert.equal(f.played[1]?.url,path === "title" ? candidate.url : undefined);
  });
}

for (const hideUnknownAudio of [false,true]) {
  for (const [description, allowed] of [
    ["Subtitles: English Audio: French", false],
    ["Subtitles: French Audio: English", true],
    ["Subtitles: English Audio: French, English", true],
  ]) {
    test("My audio separates adjacent fields (" + description + ", hide unknown " + hideUnknownAudio + ")", async t => {
      const item = reviewFile(reviewName(1), undefined, {description});
      const f = fixture(() => [addon("a",item)]);
      globalThis.detailLocal = { hideUnknownAudio };
      globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en", safetyFilter:"off" };
      t.after(() => { globalThis.detailSettings = {}; globalThis.detailLocal = {}; closeDetail(); });
      await watchEpisode(newHost(),1);
      assert.equal(f.played[0]?.url,allowed ? item.url : undefined);
    });
  }
  test("DAN DA DAN supplies no audio track (" + hideUnknownAudio + ")", async t => {
    const item = reviewFile(reviewName(1).replace("Harbour","DAN.DA.DAN"), undefined, {
      title:"DAN DA DAN S01E01 2160p", description:"DAN DA DAN S01E01 2160p"
    });
    const f = fixture(() => [addon("a",item)]);
    f.meta = async () => ({...series, name:"DAN DA DAN"});
    globalThis.detailLocal = { hideUnknownAudio };
    globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en", safetyFilter:"off" };
    t.after(() => { globalThis.detailSettings = {}; globalThis.detailLocal = {}; closeDetail(); });
    await watchEpisode(newHost(),1);
    assert.equal(f.played[0]?.url,hideUnknownAudio ? undefined : item.url);
  });
}

for (const heading of ["S01","Season 1","S01 | Danish"]) {
  test("DAN DA DAN keeps the watched team unless the heading declares Danish (" + heading + ")", async t => {
    const file = (n,team) => reviewFile("DAN.DA.DAN.S01E0" + n + ".2160p.WEB-DL.H.264-" + team + ".mkv");
    const first = file(1,"FLUX"), same = file(2,"FLUX"), other = file(2,"Other");
    same.description = "DAN DA DAN " + heading + "\n" + same.behaviorHints.filename;
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [other,same]))]);
    f.meta = async () => ({...series, name:"DAN DA DAN"});
    globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en", safetyFilter:"off" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    await watchEpisode(newHost(),1);
    episodeFrame(f,0,"en").onNextEpisode(); await flush();
    assert.equal(f.played[1]?.url,heading.includes("Danish") ? other.url : same.url);
  });
}

for (const label of ["Hungarian","Ukrainian","Danish","Greek","Romanian","Thai","Tamil","CZ"]) {
  for (const [audio, subtitle] of [[label,"English"],["English",label],["",label]]) {
    for (const kind of ["Subs","Captions"]) {
      test("My audio with hidden unknown tracks separates " + (audio || "unlabelled") + " from " + kind + "." + subtitle, async t => {
        const tags = [audio,"H.264",kind,subtitle].filter(Boolean).join(".");
        const item = reviewFile("Harbour.S01E01.2160p.WEB-DL." + tags + "-FLUX.mkv");
        const f = fixture(() => [addon("a",item)]);
        globalThis.detailLocal = { hideUnknownAudio:true };
        globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en", safetyFilter:"off" };
        t.after(() => { globalThis.detailSettings = {}; globalThis.detailLocal = {}; closeDetail(); });
        await watchEpisode(newHost(),1);
        assert.equal(f.played[0]?.url,audio === "English" ? item.url : undefined);
      });
    }
  }
}

for (const label of ["Hungarian","Ukrainian","Danish","Greek","Romanian","Thai","Tamil","CZ","French"]) {
  for (const [tag, description, allowed] of [
    [label + ".H.264.Subs.English", "", false],
    [label + ".H.264.Captions.English", "", false],
    [label + ".H.264.English.Captions", "", false],
    [label, "Audio: " + label + "\nSubtitles: English", false],
    ["H.264", "Subtitles: English | Audio: " + label, false],
    ["H.264.DDP", "Subtitles: English | Audio: " + label + ", Japanese", true],
    ["Subs." + label, "", true],
    [label + ".English", "", true],
    ["English.Subs." + label, "", true],
  ]) {
    test("Watch keeps subtitle labels separate from audio (" + label + ", " + tag + ")", async t => {
      const item = reviewFile("Harbour.S01E01.2160p.WEB-DL." + tag + "-FLUX.mkv");
      if (description) item.description = description;
      const f = fixture(() => [addon("a",item)]);
      globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en", safetyFilter:"off" };
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      await watchEpisode(newHost(),1);
      assert.equal(f.played[0]?.url,allowed ? item.url : undefined);
    });
  }
}

for (const label of ["Hungarian","Ukrainian","Danish","Greek","Romanian","Thai","Tamil","CZ"]) {
  for (const mode of ["EOF","drawer","Next"]) {
    test("My audio checks the file when the badge is silent (" + label + ", " + mode + ")", async t => {
      const first = reviewFile(reviewName(1));
      const other = reviewFile(reviewName(2).replace("HEVC",label + ".HEVC"));
      const right = reviewFile(reviewName(2).replace("HEVC","Subs." + label + ".HEVC"));
      const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [first] : [other,right]))]);
      globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en" };
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      await watchEpisode(newHost(),1);
      const start = episodeFrame(f);
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
      await flush();
      assert.equal(f.played[1]?.url,right.url);
      assert.deepEqual(f.played[1].options.fallbacks,[right.url]);
    });
  }
}

for (const [field,claim,allowed = false] of [
  ["name","The Office UK S01 COMPLETE 2160p"], ["name","Other Show S01 2160p",true],
  ["description","The Office UK 2160p"], ["title","The Office UK (2001) 2160p WEB-DL"],
  ["description","Title: Other Show",true], ["title","The Office (UK) WEB-DL HEVC"],
  ["watched title","Other Show S01"], ["watched title","The Office UK S01 COMPLETE"],
  ["description","The 100 S01 COMPLETE 2160p",true], ["description","Title: The 100",true], ["name","Other Show 2 S01 COMPLETE",true],
  ["description","9-1-1 S01 COMPLETE",true], ["title","Title: 9-1-1",true], ["description","The Office UK (2001) Season One"],
  ["description","3 Body Problem S01 COMPLETE",true], ["description","The Office US (2005) Season One",true],
  ["name","The Office US S01 COMPLETE 2160p",true], ["description","The Office US 2160p",true],
  ["title","The Office (US) 2160p WEB-DL",true], ["description","Title: The Office",true],
  ["name","[RD+] Torrentio 2160p",true], ["description","English Audio • 2160p WEB-DL\n120 seeders • 3 GB",true],
  ["title","WEB-DL HEVC HDR 2160p",true], ["description","Title: 2160p WEB-DL",true],
  ["description","The Office The Complete First Season S01",true], ["description","The Office Serie Completa S01-S05",true],
  ["description","(2024) S01",true], ["description","Title: 3 GB",true],
]) {
  for (const mode of ["Next","drawer","EOF","My audio"]) {
    test("edition check reads " + field + " before playback (" + claim.replaceAll("\n"," ") + ", " + mode + ")", async t => {
      const row = n => reviewFile(reviewName(n).replace("Harbour","The.Office"));
      const first = row(1), second = row(2);
      if (field === "watched title") {
        first.title = claim;
        Object.assign(second,reviewFile(reviewName(2).replace("Harbour","Unrelated")));
        first.name = second.name = "[RD+] 2160p English";
      } else second[field] = claim + (field === "name" ? "" : "\n" + second.behaviorHints.filename);
      const f = fixture(id => [addon("a",id.endsWith(":1") ? first : second)]);
      f.meta = async () => ({...series,name:"The Office (US)"});
      globalThis.detailSettings = { preferredAudioOnly:mode === "My audio",audioLang:"en" };
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      await watchEpisode(newHost(),1);
      const start = episodeFrame(f,0,"en");
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else if (mode === "Next") start.onNextEpisode();
      else {
        start.onPrepareNextEpisode(); await flush();
        const offer = await start.onPreloadNextEpisode();
        if (!allowed) assert.equal(offer,null);
        start.onNextEpisode("eof");
      }
      await flush();
      assert.equal(f.played[1]?.url,allowed ? second.url : undefined);
    });
  }
}
for (const mode of ["Next","drawer","My audio"]) {
  for (const style of ["Queen.of.Tears.E0#","Queen.of.Tears.EP0#","S01E0# - Lost Souls","S01E0#.Lost.Souls",
    "1x0# - Lost Souls","0# - Lost Souls","S01E0#","La.Casa.de.Papel.S01E0#","[SubsPlease] Sousou no Frieren - 0# (2160p)"]) {
    test("choice review follows the actual member and catalogue (" + style + ", " + mode + ")", async t => {
      const title = style.startsWith("Queen") ? "Queen of Tears" : style.startsWith("La.") ? "Money Heist" :
        style.startsWith("[") ? "Frieren: Beyond Journey's End" : "Harbour";
      const entry = n => {
        const file = style.replace("#",n) + (style === "S01E0#" ? ".mkv" : "." + reviewTail);
        const row = reviewFile(file,"playback/x" + n + "/" + encodeURIComponent(file));
        if (title !== "Harbour") row.description = title + " S01E0" + n;
        return row;
      };
      const right = entry(2), first = entry(1);
      const bad = { ...right,description:"Another.Show.S01E02.2160p.WEB-DL.x264.mkv" };
      const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [entry(3),bad,right]))]);
      f.meta = async () => ({ ...series,name:title });
      globalThis.detailSettings = { preferredAudioOnly:mode === "My audio" };
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      await watchEpisode(newHost(),1);
      const start = episodeFrame(f,0,"en");
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else {
        start.onPrepareNextEpisode(); await flush();
        assert.equal(await start.onPreloadNextEpisode(),null);
        start.onNextEpisode("eof");
      }
      await flush();
      assert.equal(f.played[1]?.url,right.url);
    });
  }
  for (const [before,after] of [["proxy","playback"],["playback","proxy"],["proxy","direct"],["direct","proxy"]]) {
    test("choice review accepts verified delivery changes (" + before + " to " + after + ", " + mode + ")", async t => {
      const first = formattedEpisode(1,{route:before});
      const right = formattedEpisode(2,{route:after});
      const candidates = [formattedEpisode(3,{route:after}),formattedEpisode(2,{route:after,grade:"WEBRip"}),
        formattedEpisode(2,{route:after,team:"Other"}),right];
      const play = await fromFormat(t,first,candidates,mode,after !== "direct");
      assert.equal(play?.url,right.url);
      assert.deepEqual(play.options.fallbacks,[right.url]);
    });
  }
}
for (const mode of ["prepared","Next","drawer"]) for (const kind of ["claimed day","claimed ordinal","future day",
  "available day","available ordinal","slash","spaced slash"]) {
  test("choice review checks inferred coordinates against the complete series (" + kind + ", " + mode + ")", async t => {
    const videos = [1,2,3].map(n => episodeAt(2,n));
    const usualDay = "2026-03-11";
    if (kind === "claimed day") videos[2].released = usualDay;
    if (kind === "claimed ordinal") videos[2].absoluteNumber = 14;
    const file = n => {
      const day = n === 1 ? "2026-03-10" : kind === "future day" ? "2099-03-11" : usualDay;
      if (kind.endsWith("day")) return reviewFile("Harbour." + day.replaceAll("-",".") + ".Guest." + reviewTail);
      if (kind.endsWith("ordinal")) return reviewFile("[Crew] Harbour - " + (n + 12) + " (2160p).mkv");
      const name = reviewName(n).replace("S01","S02");
      const extra = n === 1 ? "" : kind === "slash" ? "/03" : " / 03";
      return reviewFile(name,undefined,{description:"🎬 Harbour S02 E0" + n + extra + "\n📄 " + name + "\n3 GB"});
    };
    const first = file(1), right = file(2);
    const f = fixture(id => [addon("a",id === videos[0].id ? first : right)]);
    f.meta = async () => ({ ...series,videos });
    t.after(() => closeDetail());
    await openDetail(newHost(), [], "series", series.id);
    await action("open-episode",{videoId:videos[0].id});
    await flush(); await action("play-best");
    const start = episodeFrame(f,0,"en");
    const expected = kind.startsWith("available") ? right.url : undefined;
    if (mode === "prepared") {
      start.onPrepareNextEpisode(); await flush();
      assert.equal((await start.onPreloadNextEpisode())?.url,expected);
    }
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else start.onNextEpisode(mode === "prepared" ? "eof" : undefined);
    await flush();
    assert.equal(f.played[1]?.url,expected);
  });
}
const episodePackForms = ["Example S01 E01-E10 2160p", "Example.S01.E01-E10.2160p.WEB-DL",
  "Example S01 E01 - E10", "Example S01EP01-EP10 2160p", "Example S01E01-E10 2160p",
  "Example S01E01-10 2160p", "Example S01E01-S01E10 2160p"];
const episodePackNotes = ["👤 89 💾 2.71 GB ⚙️ 1337x", "🎥 WEB-DL 🎞️ HEVC 📺 HDR10\n📦 2.7 GB ⏱️ 52m\n🌐 English",
  "3 GB · WEB-DL · HEVC", "Size: 2.7 GB", "🇬🇧 / 🇫🇷", "⚡ Ready 📦 2.7 GB 🔎 Site"];
for (const mode of ["prepared","Next","drawer","My audio","labelled"]) {
  const check = (heading, layout, stats = "") => {
    test("episode pack through Detail (" + mode + ", " + heading + ", " + layout + " " + stats + ")", async t => {
      globalThis.detailSettings = { audioLang:"en", preferredAudioOnly:mode === "My audio" };
      globalThis.detailLocal = { hideUnknownAudio:mode === "labelled" };
      t.after(() => { closeDetail(); delete globalThis.detailLocal; globalThis.detailSettings = {}; });
      const allowed = !["wrong file","wrong line","excluded"].includes(layout);
      const file = n => "Example.S01E0" + n + ".2160p.WEB-DL.English.HEVC-Group.mkv";
      const make = n => {
        const selected = file(layout === "wrong file" && n === 2 ? 3 : n);
        const item = reviewFile(selected);
        if (layout === "alone" || layout === "wrong file") item.description = [heading,stats].join("\n");
        else if (layout === "excluded") item.description = n === 2 ? "Example S01 E05-E10 2160p" : "";
        else if (layout === "wrong line") item.description = n === 2 ? [heading,file(5),stats].join("\n") : "";
        else item.description = [heading,selected,stats].join("\n");
        return item;
      };
      const first = make(1), next = make(2);
      const f = fixture(id => [addon("a",id.endsWith(":1") ? first : next)]);
      f.meta = async () => ({...series,name:"Example"});
      await watchEpisode(newHost(),1);
      const start = episodeFrame(f,0,"en");
      const expected = allowed ? next.url : undefined;
      if (mode === "prepared" || mode === "labelled") {
        start.onPrepareNextEpisode(); await flush();
        assert.equal((await start.onPreloadNextEpisode())?.url,expected);
      }
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else start.onNextEpisode(mode === "Next" ? undefined : "eof");
      await flush();
      assert.equal(f.played[1]?.url,expected);
    });
  };
  for (const pack of episodePackForms) {
    check(pack,"alone");
    check(pack,"above","3 GB");
    check(pack,"wrong file");
  }
  check(episodePackForms[0],"excluded");
  if (mode === "labelled") continue;
  for (const stats of episodePackNotes) {
    check(episodePackForms[0],"above",stats);
    check(episodePackForms[4],"above",stats);
    check(episodePackForms[0],"wrong file",stats);
  }
  check("🎬 Example\n" + episodePackForms[0],"above");
  check(episodePackForms[0],"wrong line",episodePackNotes[0]);
}
for (const mode of ["prepared","Next","drawer"]) for (const kind of ["running","local","unverified","wrong"]) {
  test("episode safeguards cross a verified season boundary (" + kind + ", " + mode + ")", async t => {
    const videos = Array.from({length:14},(_,i) => ({ ...episodeAt(i < 12 ? 1 : 2,i % 12 + 1),
      absoluteNumber:kind === "unverified" ? undefined : i + 1 }));
    const release = n => reviewFile("[Crew] Harbour - " + n + " (2160p) [ABCD1234].mkv");
    const next = release(kind === "local" ? "01" : kind === "wrong" ? "14" : "13");
    const f = fixture(id => [addon("a",id === videos[11].id ? release("12") : next)]);
    f.meta = async () => ({ ...series,videos });
    t.after(() => closeDetail());
    await watchEpisode(newHost(),12);
    const start = episodeFrame(f,0,"en");
    const expected = kind === "wrong" ? undefined : next.url;
    if (mode === "prepared") {
      start.onPrepareNextEpisode(); await flush();
      assert.equal((await start.onPreloadNextEpisode())?.url,expected);
    }
    if (mode === "drawer") start.browse.play(start.browse.episodes().find(v => v.id === videos[12].id));
    else start.onNextEpisode(mode === "prepared" ? "eof" : undefined);
    await flush();
    assert.equal(f.played[1]?.url,expected);
  });
}
for (const hidden of [true,false]) for (const kind of ["other show","downgrade","new hash","named","opaque"]) {
  test("episode safeguards compare an opaque source with its catalogue (" + kind + ", hidden=" + hidden + ")", async t => {
    globalThis.detailLocal = { hideUnknownAudio:hidden };
    t.after(() => { closeDetail(); delete globalThis.detailLocal; });
    const first = reviewFile(reviewName(1)), next = reviewFile(kind === "other show" ?
      reviewName(2).replace("Harbour","Another.Show") : reviewName(2));
    first.name = next.name = "2160p English";
    first.url = "https://media.invalid/f/1/abc.mp4";
    delete first.behaviorHints.filename;
    if (kind === "new hash") {
      first.name = next.name = "[RD+] 2160p English";
      Object.assign(next,{ infoHash:"b".repeat(40),fileIdx:0 });
    }
    if (kind === "downgrade" || kind === "opaque") {
      next.url = (kind === "downgrade" ? "http:" : "https:") + "//media.invalid/f/2/abc.mp4";
      delete next.behaviorHints.filename;
    }
    const f = fixture(id => [addon("a",id.endsWith(":1") ? first : next)]);
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    start.onPrepareNextEpisode(); await flush();
    const offer = await start.onPreloadNextEpisode();
    start.onNextEpisode("eof"); await flush();
    const expected = kind === "opaque" || kind === "named" ? next.url : undefined;
    assert.deepEqual([offer?.url,f.played[1]?.url],[expected,expected]);
  });
}
for (const hidden of [true,false]) for (const style of ["P2P offer","other show","downgrade","another date","plain"]) {
  test("episode safeguards retain delivery checks on labelled fallback (" + style + ", hidden=" + hidden + ")", async t => {
    globalThis.detailLocal = { hideUnknownAudio:hidden };
    t.after(() => { closeDetail(); delete globalThis.detailLocal; });
    const first = reviewFile(reviewName(1)), next = reviewFile(style === "other show" ?
      reviewName(2).replace("Harbour","Another.Show") : reviewName(2));
    first.name = next.name = "2160p English";
    if (style === "P2P offer") next.description = "P2P";
    if (style === "downgrade") next.url = next.url.replace("https:","http:");
    if (style === "another date") next.title = "Another.Show.2026.04.19.2160p";
    const f = fixture(id => [addon("a",id.endsWith(":1") ? first : next)]);
    await watchEpisode(newHost(),1);
    const start = f.played[0].options;
    start.onSourceOutcome(first.url,{ kind:"played",width:3840,height:2160 },hidden ? {language:"en",current:()=>true} : null);
    start.onPrepareNextEpisode(); await flush();
    const offer = await start.onPreloadNextEpisode();
    start.onNextEpisode("eof"); await flush();
    const expected = style === "plain" ? next.url : undefined;
    assert.deepEqual([offer?.url,f.played[1]?.url],[expected,expected]);
  });
}
for (const mode of ["prepared","Next","drawer"]) for (const style of ["P2P title","P2P description","P2P badge",
  "P2P hash","cached size","resolved","same day","shared day","labelled day","explicit","other date title",
  "other date folder","other absolute","unique despite invalid absolute","absolute despite shared day"]) {
  test("episode safeguards in Detail (" + mode + ", " + style + ")", async t => {
    const shared = ["shared day","labelled day","explicit","absolute despite shared day"].includes(style);
    const dates = ["","2026-04-12",style === "same day" ? "2026-04-12" : "2026-04-19",
      shared ? "2026-04-19T12:00:00Z" : "2026-04-26"];
    const absolute = style === "other absolute" || style === "absolute despite shared day";
    const dated = !absolute && (style.includes("day") || style.includes("date") || style.startsWith("unique"));
    const numbers = [0,13,21,22];
    const sample = n => {
      let file = reviewName(n);
      if (dated) file = file.replace(/S01E0\d/,dates[n].slice(0,10).replaceAll("-","."));
      if (style === "labelled day") file = file.replace(".mkv",".English.mkv");
      if (absolute) file = "[Crew] Harbour - " + numbers[n] + " (2160p) [a1b2c3d4].mkv";
      const item = reviewFile(file);
      if (style === "same day") item.url = item.url.replace("/d/A/","/d/" + n + "/");
      if (style === "labelled day") item.name += " English";
      if (style === "resolved") Object.assign(item,{ infoHash:"a".repeat(40),fileIdx:n });
      if (n === 2) {
        if (style === "P2P title") item.title = "P2P";
        if (style === "P2P description") item.description = "P2P";
        if (style === "P2P badge") item.name += " (P2P)";
        if (style === "P2P hash") Object.assign(item,{ description:"P2P", infoHash:"b".repeat(40),fileIdx:n });
        if (style === "cached size") item.description = "P2P 3 GB";
        if (style === "other date title") item.title = "Another.Show.2026.04.19.2160p";
        if (style === "other date folder") item.url = item.url.replace("/d/A/","/d/Another.Show.2026.04.18.2160p/");
        if (style === "other absolute") item.title = "[Crew] Another.Show - 21 (2160p) [abcd1234].mkv";
      }
      return item;
    };
    const f = fixture(id => [addon("a",sample(Number(id.at(-1))))]);
    f.meta = async () => ({ ...series,videos:series.videos.map((v,i) => ({ ...v,released:dates[i+1],
      absoluteNumber:absolute ? numbers[i+1] : style.startsWith("unique") ? 1 : undefined })) });
    const allowed = ["P2P title","P2P description","cached size","resolved","explicit","unique despite invalid absolute","absolute despite shared day"].includes(style);
    t.after(() => closeDetail());
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    let offer;
    if (mode === "prepared") {
      start.onPrepareNextEpisode(); await flush();
      offer = await start.onPreloadNextEpisode();
    }
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else start.onNextEpisode(mode === "prepared" ? "eof" : undefined);
    await flush();
    assert.deepEqual([offer?.url,f.played[1]?.url],[allowed && mode === "prepared" && !["P2P title","P2P description","resolved"].includes(style) ?
      sample(2).url : undefined, allowed ? sample(2).url : undefined]);
  });
}
for (const mode of ["prepared","Next","drawer"]) for (const style of ["short edition","named pack","year",
  "spaced","version","Japanese","dated","unverified date","absolute","unverified running","wrong series id",
  "custom headers","proxy file","proxy token","team P2P","HDTS","Czech","bonus","hidden"]) {
  test("selection parity through Detail (" + style + ", " + mode + ")", async t => {
    const dates = ["","2026-04-12","2026-04-19","2026-04-26"];
    const running = [0,13,21,23];
    const absolute = ["absolute","unverified running","wrong series id"].includes(style);
    const video = n => {
      const episode = episodeAt(absolute ? 2 : 1,n);
      if (style === "dated") episode.released = dates[n];
      if (style === "absolute" || style === "wrong series id") episode.absoluteNumber = running[n];
      if (style === "wrong series id") episode.id = "tt8:" + running[n];
      return episode;
    };
    const name = style === "short edition" ? "The.Office.US" : style === "named pack" ? "Trailer.Park.Boys" :
      style === "year" ? "Doctor.Who.2005" : "Harbour";
    const source = (n, bad = false) => {
      let file = reviewName(n).replace("Harbour",name);
      if (style === "Japanese" || absolute) file = "[SubsPlease] Harbour - " +
        (absolute ? (style === "unverified running" ? n + 12 : running[n]) : "0" + n) + " (2160p) [aabbccd" + n + "].mkv";
      if (style === "dated" || style === "unverified date") file = file.replace(/S01E\d+/,(bad ? (style === "dated" ? "2026-04-13" : "2026-04-11") : dates[n]).replaceAll("-","."));
      if (style === "version") file = file.replace(/(S01E\d+)/,"$1v2");
      if (style === "spaced") file = file.replace("S01E","S01 E");
      if (style === "team P2P") file = file.replace("Group","P2P");
      if (style === "HDTS") file = file.replace("WEB-DL","HDTS");
      if (style === "unverified date" || style === "unverified running" || style === "custom headers") {
        file = file.replace(".mkv",".English.mkv");
      }
      if (bad) {
        if (style === "short edition") file = file.replace(".US.",".");
        else if (style === "year") file = file.replace(".2005.",".1963.");
        else if (style === "bonus") file = file.replace(".2160p",".Behind.the.Scenes.2160p");
        else if (style === "version") file = file.replace("Harbour","Different.Show");
        else if (absolute || style === "Japanese") file = file.replace(" - " + (style === "unverified running" ? 14 : absolute ? 21 : "02")," - " + (style === "unverified running" ? 15 : absolute ? 14 : "03"));
        else if (style === "Czech") file = file.replace("HEVC","Czech.TrueHD.HEVC");
        else file = file.replace("E02","E03");
      }
      const row = reviewFile(file);
      if (style === "named pack") row.title = "Trailer Park Boys Complete Series S01-S05 2160p\n📁 " + file;
      if (style === "team P2P") row.description = file;
      if (["custom headers","unverified running","wrong series id","unverified date"].includes(style)) row.name += " English";
      if (style === "custom headers") row.behaviorHints.proxyHeaders = { request:{ Referer:"https://other.invalid/" } };
      if (style === "proxy file") row.url = "https://proxy.invalid/proxy/stream/" + file + "?d=" + encodeURIComponent(row.url);
      if (style === "proxy token") row.url = "https://proxy.invalid/token/proxy/stream/" + file;
      if (style === "Czech") {
        row.url = "https://worker.invalid/api/v1/debrid/playback/config/a/b/" + file;
        if (!bad) row.description = "Audio: English";
      }
      if (style === "hidden" && n === 2) row.description = "viewer-excluded";
      if (["short edition","bonus"].includes(style) && bad) row.description = "English";
      if (style === "bonus" && bad) row.behaviorHints.videoSize = 90_000_000;
      return row;
    };
    const first = source(1), right = source(2), bad = source(2,true);
    const blocked = ["custom headers","wrong series id","hidden"].includes(style);
    const f = fixture(id => [addon("a", ...(id === video(1).id ? [first] : blocked ? [right] : [bad,right]))]);
    f.meta = async () => ({ ...series, name:name.replaceAll("."," "), videos:[1,2,3].map(video) });
    const audio = style === "Japanese" ? "ja" : "en";
    globalThis.detailSettings = { audioLang:audio, preferredAudioOnly:mode === "drawer", safetyFilter:"off", hideWords:"viewer-excluded" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    await openDetail(newHost(), [], "series", series.id);
    await action("open-episode", {videoId:video(1).id}); await flush();
    await action("play-best");
    const start = episodeFrame(f,0,audio);
    if (style === "wrong series id") assert.equal(start.onPrepareNextEpisode,undefined);
    if (mode === "prepared" && style !== "wrong series id") {
      start.onPrepareNextEpisode(); await flush();
      const offer = await start.onPreloadNextEpisode();
      if (blocked || style.startsWith("proxy") || style === "Czech") assert.equal(offer,null);
      else assert.equal(offer?.url,right.url);
    }
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else start.onNextEpisode(mode === "Next" ? undefined : "eof");
    await flush();
    assert.equal(f.played[1]?.url,blocked ? undefined : right.url);
    if (!blocked) assert.deepEqual(f.played[1].options.fallbacks,
      style === "short edition" || style === "Czech" && mode !== "drawer" ? [right.url,bad.url] : [right.url]);
  });
}
for (const mode of ["prepared","manual","drawer"]) {
  for (const shape of ["dashed text","dashed file","hash index","ids","folder","mixed","notWebReady","HLS","HLS no hint",
    "HLS stale proof","HLS no proof","HLS from direct","direct from HLS","old mirrors","one missing group"]) {
    test("episode recheck through Detail (" + mode + ", " + shape + ")", async t => {
      const playlist = n => shape.startsWith("HLS") ? shape !== "HLS from direct" || n !== 1 : shape === "direct from HLS" && n === 1;
      function release(n, copy = 1) {
        const file = reviewName(n);
        const item = reviewFile(file);
        if (shape === "dashed file") return reviewFile("[Crew] Harbour - 0" + n + " (2160p HEVC).mkv");
        if (shape === "dashed text") {
          delete item.behaviorHints.filename;
          item.description = "Harbour - 0" + n;
          item.url = "https://cdn.invalid/watch/k" + n;
        }
        if (shape === "ids") item.url = "https://node" + n + ".invalid/dl?id=k" + n + copy + "&sig=abc" + n;
        if (shape === "hash index") item.url = "https://media.invalid/p/" + "a".repeat(40) + "/" + (n - 1);
        if (shape === "folder") item.url = item.url.replace("/A/", "/fr/");
        if (shape === "mixed") {
          item.url = item.url.replace("/A/", "/C" + copy + "/");
          item.description = copy === 2 ? "Audio: Italian, French" : "Audio: English, Italian";
        }
        if (shape === "notWebReady") item.behaviorHints.notWebReady = true;
        if (playlist(n)) item.url = "https://media.invalid/show/" + n + "/master.m3u8";
        if (shape === "HLS no hint") delete item.behaviorHints.filename;
        if (shape === "one missing group" && n === 2) delete item.behaviorHints.bingeGroup;
        if (shape === "old mirrors") {
          delete item.behaviorHints.filename;
          item.url = "https://media.invalid/p/mirror" + copy + "?token=m" + n;
        }
        return item;
      }
      const from = release(1), right = release(2), prior = shape === "old mirrors" ? [from,release(1,2)] : [from];
      const rows = shape === "old mirrors" ? [release(2,2),release(2,3)] :
        shape === "mixed" ? [release(2,2),right] : shape === "ids" ? [right,release(2,2),release(2,3)] :
        shape === "HLS no hint" ? [right] : [release(3),right];
      const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? prior : rows))]);
      globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en" };
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      await watchEpisode(newHost(),1);
      const start = f.played[0].options;
      if (playlist(1)) start.onSourceOutcome(from.url, {kind:"played"}, shape === "HLS no proof" ? null :
        { language:"", current:() => shape !== "HLS stale proof", hls:true, width:3840, height:2160 });
      else episodeFrame(f,0,"en");
      const blocked = ["HLS stale proof","HLS no proof","old mirrors"].includes(shape);
      if (mode === "prepared") {
        start.onPrepareNextEpisode(); await flush();
        const offer = await start.onPreloadNextEpisode();
        if (blocked || ["notWebReady","HLS","HLS no hint","HLS from direct","hash index","ids","dashed text"].includes(shape)) assert.equal(offer,null);
        else assert.equal(offer?.url,right.url);
      }
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else start.onNextEpisode(mode === "prepared" ? "eof" : undefined);
      await flush();
      assert.equal(f.played[1]?.url, blocked ? undefined : right.url);
      if (!blocked) assert.deepEqual(f.played[1].options.fallbacks, shape === "ids" ? rows.map(row => row.url) :
        shape === "mixed" ? [right.url,rows[0].url] : [right.url]);
    });
  }
}
for (const labelled of [true,false]) {
  test("episode recheck renews only the accepted sibling twice (" + (labelled ? "height" : "no labelled height") + ")", async t => {
    const source = releaseMember(1), third = releaseMember(3);
    const copy = generation => {
      const item = releaseMember(2, "V1.", labelled ? {} : { height:"", label:"[RD+]" });
      item.url += "?token=variant" + generation;
      return item;
    };
    const f = await openNews(t, id => [addon(newsBase, id.endsWith(":1") ? source : id.endsWith(":3") ? third : copy(f.refreshes.length))]);
    episodeFrame(f).onNextEpisode("eof"); await flush();
    const options = f.played[1].options;
    const recovery = options.recoveryForEpisode(copy(0).url);
    assert.ok(recovery);
    const refresh = () => recovery.next(2160, new AbortController().signal, () => true);
    assert.equal(await refresh(),copy(1).url);
    assert.equal(await refresh(),null);
    const proof = { language:"en", current:() => true };
    options.onSourceOutcome(copy(1).url, {kind:"played", width:3840, height:2160}, proof);
    recovery.rearm(copy(0).url);
    assert.equal(await refresh(),null);
    recovery.rearm(copy(1).url);
    assert.equal(await refresh(),copy(2).url);
    assert.equal(await refresh(),null);
    assert.equal(options.recoveryForEpisode(copy(2).url), recovery);
    options.onSourceOutcome(copy(2).url, {kind:"played", width:3840, height:2160}, proof);
    options.onNextEpisode("eof"); await flush();
    assert.equal(f.played[2]?.url,third.url);
    assert.deepEqual(f.providers, [[newsBase],[newsBase]]);
  });
}
const aggregateBase = "https://aggregate.invalid/manifest.json";
const formatGroup = "aggregate.invalid|1080p|WEB-DL";
function routeCode(id, length) {
  let state = BigInt(id + 1) * 0x9E3779B97F4A7C15n;
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
  return Array.from({ length }, () => {
    state = BigInt.asUintN(64, state * 6364136223846793005n + 1442695040888963407n);
    return alphabet[Number(state >> 58n)];
  }).join("");
}
function formattedEpisode(n, { route = "proxy", team = "Group", grade = "WEB-DL", language = "", group,
  code, height = 1080, label = language } = {}) {
  const file = "Harbour.S01E0" + n + "." + height + "p." + grade + ".H.264-" + team + ".mkv";
  const base = "https://aggregate.invalid/api/v1/";
  const id = n * 10 + ["Group", "First", "Second", "Third", "Fourth", "Fifth"].indexOf(team);
  const paths = {
    proxy: base + "proxy/" + (code ?? "e." + routeCode(id, 43) + "." + routeCode(id + 200, 400)) + "/" + file,
    playback: base + "debrid/playback/" + routeCode(1, 43) + "/-/" + routeCode(id, 86) + "/" + (code ?? routeCode(id + 100, 22)) + "/" + file,
    engine: base + "engine/stream/" + (code ?? routeCode(id, 128)),
    worker: "https://worker.invalid/dl/" + (code ?? "a" + id + "b") + "/" + file,
    direct: "https://cdn.invalid/f" + n + "/" + file,
  };
  return {
    url: paths[route], name: (label.includes("English") ? "EN " : "") + "✅ • " + height + "p\n📦1.4 GB" +
      (label ? "\n🌐 " + label.replaceAll("|", " | ") : ""),
    description: file + "\n👤 21 💾 1.4 GB ⚙️ Index",
    behaviorHints: { filename: file, bingeGroup: group ?? formatGroup + (language ? "|" + language : ""), videoSize: 1_400_000_000 },
  };
}
for (const route of ["worker","proxy","playback"]) for (const mode of ["Next","drawer","EOF","My audio"]) {
  for (const scenario of ["other team","only mirrors","mixed units","unknown audio"]) {
    test("strict labelled episodes keep the closest watched file (" + route + ", " + mode + ", " + scenario + ")", async t => {
      const entry = (n,id,team,size) => {
        const code = route === "proxy" ? "e." + routeCode(id,43) + "." + routeCode(id+90,400) :
          route === "playback" ? routeCode(id,22) : "a" + id + "b";
        const row = formattedEpisode(n,{route,team,code});
        row.name = "[RD+] 1080p English";
        row.description = row.behaviorHints.filename;
        if (typeof size === "string") {
          delete row.behaviorHints.videoSize;
          row.description += "\n" + size;
        } else row.behaviorHints.videoSize = size;
        return row;
      };
      const from = entry(1,1,"FLUX",1_400_000_000);
      const near = entry(2,2,"FLUX",scenario === "mixed units" ? "1.4 GB" : 1_400_000_000);
      const far = entry(2,3,"FLUX",scenario === "mixed units" ? "1.36 GB" : 14_000_000_000);
      const rows = [far,near];
      if (scenario === "other team") rows.unshift(entry(2,4,"CAKES[TGx]",39_000_000_000));
      if (scenario === "unknown audio") near.name = "[RD+] 1080p";
      globalThis.detailLocal = {hideUnknownAudio:true};
      globalThis.detailSettings = {preferredAudioOnly:mode === "My audio",audioLang:"en"};
      t.after(() => { globalThis.detailSettings = {}; globalThis.detailLocal = {}; });
      const f = await openNews(t,id => [addon(aggregateBase,...(id.endsWith(":1") ? [from] : rows))],[aggregateBase]);
      const { url,options } = f.played[0];
      options.onSourceOutcome(url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>true});
      if (mode === "drawer") options.browse.play(options.browse.episodes()[1]);
      else if (mode === "Next") options.onNextEpisode();
      else {
        options.onPrepareNextEpisode(); await flush();
        assert.equal(await options.onPreloadNextEpisode(),null);
        options.onNextEpisode("eof");
      }
      await flush();
      assert.equal(f.played[1]?.url,scenario === "unknown audio" ? far.url : near.url);
    });
  }
}
for (const route of ["proxy","playback"]) for (const mode of ["Next","drawer","My audio"]) {
  for (const heading of ["S01 • E0#","🎬 Harbour (2022) 🍂 S01 🎞️ E0#","1.4 GB (S01 pack)",
    "Harbour MULTi S01","📂 Harbour S01 1080p WEB-DL ┈➤ @","📁 Harbour.S01.1080p.WEB-DL-Group/@"]) {
    test("watched team survives provider headings (" + route + ", " + mode + ", " + heading + ")", async t => {
      const file = n => {
        const item = formattedEpisode(n,{route});
        const line = heading.replace("#",n).replace("@",item.behaviorHints.filename);
        item.description = line + "\n" + item.description;
        return item;
      };
      const right = file(2), other = formattedEpisode(2,{route,team:"Other"});
      const play = await fromFormat(t,file(1),[other,right],mode);
      assert.equal(play?.url,right.url);
    });
  }
}

for (const mode of ["Next","drawer","EOF"]) for (const token of ["FRENCH","ITA","VFF","RUS","LATINO","Half.Loop.GERMAN.REPACK",
  "French Lessons","Speak Spanish","The French Connection","FRENCH.PROPER","Subs.French"]) {
  test("My audio distinguishes pre-resolution audio from titles (" + mode + ", " + token + ")", async t => {
    const title = token.includes(" ") ? token : "Half Loop";
    const first = reviewFile(reviewName(1)), item = reviewFile(reviewName(2).replace("2160p",token.replaceAll(" ",".") + ".2160p"));
    const f = fixture(id => [addon("a",id.endsWith(":1") ? first : item)]);
    f.meta = async () => ({...series,videos:series.videos.map(v => v.episode === 2 ? {...v,title} : v)});
    globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    await flush();
    assert.equal(f.played[1]?.url,token === title || token === "Subs.French" ? item.url : undefined);
  });
}
for (const name of ["Russian Doll","The Spanish Princess","The Italian Job Show","German Crime Story","The French Dispatch",
  "The Turkish Detective","Dutch Uncle"]) for (const style of ["repeat","heading","explicit"]) {
  test("My audio separates the catalogue title from track claims (" + name + ", " + style + ")", async t => {
    const file = n => {
      const row = reviewFile(reviewName(n).replace("Harbour",name.replaceAll(" ",".")));
      row.description = style === "heading" ? name + " S01E0" + n + "\n2160p" : row.behaviorHints.filename;
      if (style === "explicit" && n === 2) row.description += "\nAudio: French";
      return row;
    };
    const first = file(1), next = file(2);
    const f = fixture(id => [addon("a",id.endsWith(":1") ? first : next)]);
    f.meta = async () => ({...series,name});
    globalThis.detailSettings = { preferredAudioOnly:true, audioLang:"en" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    await watchEpisode(newHost(),1);
    assert.equal(f.played[0]?.url,first.url);
    episodeFrame(f,0,"en").onNextEpisode(); await flush();
    assert.equal(f.played[1]?.url,style === "explicit" ? undefined : next.url);
  });
}

for (const mode of ["Next","EOF","drawer","labelled"]) for (const shape of ["day","number","country","country alone","title","annotation"]) {
  test("chapter evidence chooses the closest matching file (" + mode + ", " + shape + ")", async t => {
    t.after(() => { closeDetail(); delete globalThis.detailLocal; });
    const make = text => reviewFile("Harbour" + text + "." + reviewTail);
    const dated = shape === "day" || shape === "number", country = shape.startsWith("country");
    const first = make(dated ? ".2026.03.10.Guest" : ".S01E01");
    const right = make(shape === "day" ? ".2026.03.11.Guest" : shape === "title" ? ".S01E02.24" :
      shape === "annotation" ? ".S01E02.(E12)" : shape === "country alone" ? ".UK.S01E02" : ".S01E02");
    const extra = make(dated ? ".2026.03.27.Guest" : country ? ".UK.S01E02" : ".S01E02.(E03)");
    if (mode === "labelled") {
      globalThis.detailLocal = {hideUnknownAudio:true};
      for (const item of [first,right,extra]) item.name = "[RD+] 2160p English";
    }
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : shape === "country alone" ? [right] : [extra,right]))]);
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,shape === "country alone" ? undefined : right.url);
  });
}

function suppliedEpisode(provider, n, patch = {}) {
  const row = formattedEpisode(n,{route:"direct",...patch});
  const file = encodeURIComponent(row.behaviorHints.filename);
  // Opaque services must supply distinct addresses for distinct files.
  const key = patch.team ? 8 : patch.grade ? 9 : n;
  const hash = String(key).repeat(40), id = "Synthetic" + key + "87";
  row.url = {
    "Comet": "https://comet.invalid/cfg/playback/" + hash + "/0/1/1/" + n + "/" + file,
    "Comet by number": "https://comet.invalid/cfg/playback/" + hash + "/0/1/1/" + n,
    "MediaFusion": "https://fusion.invalid/streaming_provider/cfg/playback/realdebrid/" + hash + "/1/" + n + "/" + file,
    "TorBox": "https://store-00" + n + ".wnam.tb-cdn.io/dld/" + id + "?token=synthetic" + n,
    "AllDebrid": "https://ab" + n + "c.debrid.it/dl/" + id + "/" + file,
    "Premiumize": "https://cdn" + n + ".energycdn.com/dl/" + id + "/999/0/code.01/" + file,
    "Easynews": "https://members.easynews.com/dl/auto/auto/" + hash + n + ".mkv/" + file,
    "signed Easynews": "https://members.easynews.com/dl/" + id + "/" + file + "?sig=synthetic" + n,
  }[provider];
  return row;
}
for (const provider of ["Comet","Comet by number","MediaFusion","TorBox","AllDebrid","Premiumize","Easynews","signed Easynews"]) {
  for (const route of ["playback","proxy"]) for (const mode of ["EOF","Next","drawer","My audio"]) {
    test("provider handoff keeps the returned member of the watched team (" + provider + ", " + route + ", " + mode + ")", async t => {
      const first = formattedEpisode(1,{route}), right = suppliedEpisode(provider,2);
      const rows = [formattedEpisode(2,{route,team:"Other"}),suppliedEpisode(provider,3),
        suppliedEpisode(provider,2,{grade:"WEBRip"}),suppliedEpisode(provider,2,{team:"Other"}),right];
      globalThis.detailSettings = { preferredAudioOnly:mode === "My audio", audioLang:"en" };
      t.after(() => { globalThis.detailSettings = {}; });
      const f = await openNews(t,id => [addon(aggregateBase,...(id.endsWith(":1") ? [first] : rows))],[aggregateBase]);
      const { url,options } = f.played[0];
      options.onSourceOutcome(url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>true});
      if (mode === "drawer") options.browse.play(options.browse.episodes()[1]);
      else if (mode === "Next") options.onNextEpisode();
      else {
        options.onPrepareNextEpisode(); await flush();
        assert.equal(await options.onPreloadNextEpisode(),null);
        assert.equal(f.played.length,1);
        options.onNextEpisode("eof");
      }
      await flush();
      assert.equal(f.played[1]?.url,right.url);
      assert.equal(f.played[1].options.fallbacks[0],right.url);
    });
  }
  for (const direction of ["return","same route","alone"]) {
    test("provider handoff works with a single matching response (" + provider + ", " + direction + ")", async t => {
      const before = direction === "alone" ? formattedEpisode(1) : suppliedEpisode(provider,1);
      const right = direction === "return" ? formattedEpisode(2) : suppliedEpisode(provider,2);
      assert.equal((await fromFormat(t,before,[right]))?.url,right.url);
    });
  }
}

for (const mode of ["Next","drawer","My audio"]) for (const prefix of ["Other Show • S01E02","52m · S01E02",
  "Folder FRENCH > ","Audio: French > ","Audio: RUS > ","Folder VFF > ","Subtitle: French > "]) {
  test("Detail preserves independent heading facts (" + mode + ", " + prefix + ")", async t => {
    const item = formattedEpisode(2);
    item.description = prefix + (prefix.endsWith(" ") ? "" : "\n") + item.behaviorHints.filename;
    const foreign = /^(Folder|Audio)/.test(prefix);
    const clean = formattedEpisode(2,{code:"mirror2"});
    const choices = foreign && mode !== "My audio" ? [item,clean] : [item];
    const expected = foreign ? choices[1]?.url : item.url;
    assert.equal((await fromFormat(t,formattedEpisode(1),choices,mode))?.url,expected);
  });
}

async function fromFormat(t, from, rows, mode = "Next", prepareOnly = true) {
  globalThis.detailSettings = { preferredAudioOnly: mode === "My audio" };
  t.after(() => { globalThis.detailSettings = {}; });
  const f = await openNews(t, id => [addon(aggregateBase, ...(id.endsWith(":1") ? [from] : rows))], [aggregateBase]);
  const { url, options } = f.played[0];
  options.onSourceOutcome(url, { kind: "played", width: 1920, height: 1080 }, { language: "en", current: () => true });
  if (mode === "drawer") options.browse.play(options.browse.episodes()[1]);
  else {
    options.onPrepareNextEpisode(); await flush();
    if (prepareOnly) assert.equal(await options.onPreloadNextEpisode(), null, "a service action must wait for playback");
    assert.equal(f.played.length, 1);
    options.onNextEpisode("eof");
  }
  await flush();
  return f.played[1];
}
for (const mode of ["Next", "drawer", "My audio"]) for (const route of ["proxy", "playback", "worker", "direct"]) {
  for (const language of ["", "Unknown", "English", "Multi", "Dual Audio", "English|French"]) {
    test("fixed release K keeps the team first and the other teams in reserve (" + route + ", " + language + ", " + mode + ")", async t => {
      const entry = (n, team) => formattedEpisode(n, { route, team, language });
      const same = entry(2, "Group"), others = ["First", "Second", "Third", "Fourth", "Fifth"].map(team => entry(2, team));
      const play = await fromFormat(t, entry(1, "Group"), [entry(3, "Group"), ...others, same], mode, route !== "direct");
      assert.equal(play?.url, same.url);
      assert.deepEqual(new Set(play.options.fallbacks), new Set([same, ...others].map(row => row.url)));
    });
  }
  for (const shape of ["other teams only", "prefer team over labelled", "lower grade", "wrong episode", "drop language", "gain language", "drop two languages"]) {
    test("fixed release K " + shape + " (" + route + ", " + mode + ")", async t => {
      const from = formattedEpisode(1, { route, language: shape === "drop language" ? "English" :
        shape === "drop two languages" ? "English|French" : "" });
      const same = formattedEpisode(2, { route, language: shape === "gain language" ? "English" : "" });
      const other = formattedEpisode(2, { route, team: "Other", grade: shape === "lower grade" ? "WEBRip" : "WEB-DL", label: "English" });
      const rows = shape === "prefer team over labelled" ? [other, same] : shape === "wrong episode" ? [formattedEpisode(3, { route })] :
        shape === "other teams only" || shape === "lower grade" ? [other] : [same];
      const play = await fromFormat(t, from, rows, mode, route !== "direct");
      const allowed = !["wrong episode", "lower grade"].includes(shape);
      assert.equal(play?.url, allowed ? (shape === "other teams only" ? other.url : same.url) : undefined);
      if (shape === "prefer team over labelled") assert.deepEqual(play.options.fallbacks, [same.url, other.url]);
    });
  }
}
for (const route of ["proxy", "playback", "engine", "worker"]) for (const mode of ["Next", "drawer"]) {
  for (const shape of ["embedded E7", "2x", "2x08", "s03", "fr", "full conflict", "readable E7", "wrong origin", "missing hint"]) {
    test("explicit media route separates encoded data from coordinates (" + route + ", " + mode + ", " + shape + ")", async t => {
      const entry = n => {
        const fragment = n === 1 ? "ok" : shape === "full conflict" ? "S01E03" : shape;
        const code = "vT9wY5TqB1N-" + fragment.replaceAll(" ", "") + "-a3sKf2YmL9" + n;
        return formattedEpisode(n, { route, code: route === "proxy" ? "e.F6zBe0uW8kY." + code : code });
      };
      const first = entry(1), next = entry(2);
      if (shape === "readable E7") next.url = next.url.replace(/\/vT9[^/]+|\/e\.F6z[^/]+/, "/Episode-7");
      if (shape === "wrong origin") next.url = next.url.replace(/\/\/[^/]+/, "//unrelated.invalid");
      if (shape === "missing hint") delete next.behaviorHints.filename;
      const play = await fromFormat(t, first, [next], mode);
      const opaqueSeason = shape === "s03";
      const movedPlayback = (route === "playback" || route === "worker") && shape === "wrong origin";
      const embedded = (route === "proxy" || route === "playback") && ["2x08","full conflict"].includes(shape);
      const allowed = opaqueSeason || movedPlayback || embedded || ["embedded E7", "2x", "fr"].includes(shape) || (shape === "missing hint" && route !== "engine");
      assert.equal(play?.url, allowed ? next.url : undefined);
    });
  }
}

for (const mode of ["Next", "drawer", "My audio"]) for (const kind of ["playback", "proxy", "unnamed", "unknown"]) {
  for (const [before, after] of [["English", ""], ["", "English"], ["English", "English"], ["", ""], ["English", "wrong episode"]]) {
    test("explicit media route KN (" + kind + ", " + before + " to " + after + ", " + mode + ")", async t => {
      const entry = (n, language, team = "Group") => {
        const id = n * 10 + team.length;
        const item = formattedEpisode(n, { route: kind === "proxy" ? "proxy" : "playback", team, language, label: "" });
        if (kind === "unnamed") item.url = "https://worker.invalid/dl/" + routeCode(90, 72) + id;
        if (kind === "unknown") item.url = item.url.replace(item.behaviorHints.filename, "unknown");
        return item;
      };
      const wrong = after === "wrong episode";
      const same = entry(wrong ? 3 : 2, wrong ? "" : after);
      const rows = wrong ? [same] : [entry(2, after, "Others"), same];
      const play = await fromFormat(t, entry(1, before), rows, mode);
      assert.equal(play?.url, wrong ? undefined : same.url);
      if (!wrong && before !== after) assert.deepEqual(play.options.fallbacks, [same.url]);
    });
  }
}
for (const marker of ["File: ", "Name: ", "🎬 ", "📁 ", "📂 ", "🗂️ ", "📺 "]) {
  test("described episode keeps an exact name following a field marker (" + marker + ")", async t => {
    const first = formattedEpisode(1), next = formattedEpisode(2);
    next.description = marker + next.description;
    assert.equal((await fromFormat(t, first, [next]))?.url, next.url);
  });
}
for (const leaf of ["S01E02/E03.mkv", "media/03.mkv", "ep3.mp4", "Harbour-3.mkv", "play/tt7/1/3", "S02/02.mkv",
  "Harbour.103.mkv", "Cap.103.mkv", "[03].mkv", "03v2.mkv", "S01.03.mkv", "Folge.3.mkv", "Part.3.mkv", "03of06.mkv"]) {
  test("delivery protections keep another episode out of short file addresses (" + leaf + ")", async t => {
    const make = path => ({ url: "https://cdn.invalid/" + path, name: "1080p English", behaviorHints: { bingeGroup: "edition" } });
    const good = make("media/02.mkv");
    const play = await fromFormat(t, make("media/01.mkv"), [make(leaf), good], "Next", false);
    assert.equal(play?.url, good.url);
    assert.deepEqual(play.options.fallbacks, [good.url]);
  });
}
for (const reason of ["[RD❌]", "Not Cached", "Uncached", "[RD download]", "stale list", "cached to direct", "foreign only"]) {
  test("delivery protections keep the fixed release from taking " + reason, async t => {
    const first = formattedEpisode(1), next = formattedEpisode(2, { team: "Others" });
    first.name = "[RD+] 1080p";
    const rows = [next];
    if (reason === "stale list") {
      first.url = "https://cdn.invalid/stream/k1";
      rows.splice(0, 1, first, ...["k2", "k3"].map(id => ({ url: "https://cdn.invalid/stream/" + id,
        name: "[RD+] 1080p English", behaviorHints: { bingeGroup: formatGroup } })));
    } else if (reason !== "cached to direct") next.name = (reason === "foreign only" ? "[RD+] French" : reason) + " 1080p";
    assert.equal(await fromFormat(t, first, rows), undefined);
  });
}

for (const change of ["opaque to name", "name to opaque", "missing member", "weaker grade", "unpaired origin",
  "masked conflict", "invalid current key", "malformed current query", "new redirect", "foreign only"]) {
  test("delivery protections require matching proof for a named or hidden action file (" + change + ")", async t => {
    const entry = n => {
      const row = formattedEpisode(n, { route: "playback", language: "English" });
      row.name = "1080p English";
      if (change !== "name to opaque" && change !== "new redirect") row.url = row.url.replace(row.behaviorHints.filename, "unknown");
      return row;
    };
    const first = entry(1), next = entry(2);
    if (change === "opaque to name") next.url = next.url.replace("unknown", next.behaviorHints.filename);
    if (change === "name to opaque") next.url = next.url.replace(next.behaviorHints.filename, "unknown");
    if (change === "missing member") delete next.behaviorHints.filename;
    if (change === "weaker grade") next.description = next.behaviorHints.filename = next.behaviorHints.filename.replace("WEB-DL", "WEBRip");
    if (change === "unpaired origin") next.url = next.url.replace("aggregate.invalid", "other.invalid");
    if (change === "masked conflict") next.description = "File: Harbour.S01E03.1080p.WEB-DL.H.264-Group.mkv";
    if (change === "invalid current key") first.url = "https://aggregate.invalid/api/v1/proxy/e..broken/" + first.behaviorHints.filename;
    if (change === "malformed current query") first.url += "?redirect=true";
    if (change === "new redirect") next.url += "?redirect=true";
    if (change === "foreign only") next.name = "French 1080p";
    assert.equal((await fromFormat(t, first, [next]))?.url, ["foreign only","opaque to name","name to opaque"].includes(change) ? next.url : undefined);
  });
}
for (const change of ["matching route", "new action", "new origin", "new route", "malformed", "wrong number"]) {
  test("delivery protections survive the labelled-only selector (" + change + ")", async t => {
    globalThis.detailLocal = { hideUnknownAudio: true };
    t.after(() => { globalThis.detailLocal = {}; });
    const entry = n => {
      const row = formattedEpisode(n, { route: "proxy", code: "ZGF0YQ" + n, language: "English" });
      row.name = "1080p English";
      row.description = row.behaviorHints.filename;
      return row;
    };
    const first = entry(1), next = entry(2);
    if (change === "new action") first.url = "https://cdn.invalid/plain/" + first.behaviorHints.filename;
    if (change === "new origin") next.url = next.url.replace("aggregate.invalid", "other.invalid");
    if (change === "new route") next.url = next.url.replace("/proxy/", "/debrid/playback/part/-/data/");
    if (change === "malformed") next.url = next.url.replace("ZGF0YQ2", "e..missing");
    if (change === "wrong number") next.url = next.url.replace("S01E02", "S01E03");
    const play = await fromFormat(t, first, [next]);
    assert.equal(play?.url, ["matching route","new action","new route"].includes(change) ? next.url : undefined);
  });
}
for (const change of ["new playback", "new worker", "new origin", "new query", "matching route"]) {
  test("delivery protections also bind the next file after the cold direct recheck (" + change + ")", async t => {
    const first = episodeLink(1, "a", "from", "English"), next = episodeLink(2, "b", "next", "English");
    if (change !== "new playback" && change !== "new worker") first.url = first.url.replace("/from/", "/dl/a1b/");
    next.url = next.url.replace("/next/", change === "new playback" ? "/api/v1/debrid/playback/abcdef/-/box/data/" : "/dl/a2b/");
    if (change === "new origin") next.url = next.url.replace("media.invalid", "other.invalid");
    if (change === "new query") next.url += "?token=unexpected";
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [first] : f.refreshes.length ? [next] : []))]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f, 0, "en");
    start.onMainEnglish(first.url, { width: 3840, height: 2160, current: () => true });
    start.onNextEpisode("eof"); await flush();
    assert.deepEqual(f.refreshes, ["tt7:1:2"]);
    assert.equal(f.played[1]?.url, change === "matching route" ? next.url : undefined);
  });
}

for (const mode of ["Next", "drawer", "My audio"]) for (const [before, after] of [
  ["English", ""], ["", "English"], ["English", "Multi"], ["English", "Unknown"], ["English", "English|French"],
  ["English|French", "English"], ["Multi", ""], ["Group", "Group"],
]) {
  test("language suffix KL and default team KM stay on the watched file (" + mode + ", " + before + " to " + after + ")", async t => {
    const entry = (n, language, team = "Group") => formattedEpisode(n, { route: "worker", code: "" + team.length + n, language, label: "", team });
    const same = entry(2, after), other = entry(2, after === "Group" ? "Other" : after, "Other");
    const play = await fromFormat(t, entry(1, before), [other, same], mode);
    assert.equal(play?.url, same.url);
    assert.deepEqual(play.options.fallbacks, [same.url]);
  });
}

for (const mode of ["Next","drawer","My audio"]) for (const shape of ["suffix only","both files","wrong team","wrong grade","better"]) {
  test("same-team audio variants use a different language last (" + mode + ", " + shape + ")", async t => {
    const entry = (n, language, code, team = "Group", grade = "WEB-DL") => {
      const item = formattedEpisode(n, {route:"worker",language,code,team,grade,label:""});
      if (shape !== "suffix only" && language) {
        const file = item.behaviorHints.filename;
        item.behaviorHints.filename = file.replace("H.264",language.toUpperCase() + ".H.264");
        item.description = item.description.replace(file,item.behaviorHints.filename);
        item.url = item.url.replace(file,item.behaviorHints.filename);
      }
      return item;
    };
    const first = entry(1,"English","a1");
    const candidate = entry(2,"French","a2",shape === "wrong team" ? "Other" : "Group",
      shape === "wrong grade" ? "BluRay.REMUX" : "WEB-DL");
    const rows = [candidate];
    if (shape === "better") rows.push(entry(2,"English","a3"));
    const play = await fromFormat(t,first,rows,mode);
    const allowed = !shape.startsWith("wrong") && mode !== "My audio";
    assert.equal(play?.url,shape === "better" ? rows[1].url : allowed ? candidate.url : undefined);
    if (shape === "better") assert.deepEqual(play.options.fallbacks,
      allowed ? [rows[1].url,candidate.url] : [rows[1].url]);
  });
}
for (const shape of ["not language", "other team", "another grade", "other installation", "other base", "stale height", "lower",
  "foreign group", "explicit foreign", "no filename", "unnamed group", "hash", "changed audio", "weak group", "no grade",
  "two groups", "no team", "another season", "another show"]) {
  test("language suffix cannot mask a release change (" + shape + ")", async t => {
    const first = formattedEpisode(1, { language: "English" });
    const next = formattedEpisode(2, { team: shape === "other team" ? "Another" : "Group",
      grade: shape === "another grade" ? "BluRay.REMUX" : "WEB-DL", height: shape === "lower" ? 720 : 1080,
      label: shape === "explicit foreign" ? "French" : "" });
    const a = first.behaviorHints, b = next.behaviorHints;
    if (shape === "not language") a.bingeGroup = formatGroup + "|Crew";
    if (shape === "other installation") next.url = next.url.replace("aggregate.invalid", "other.invalid");
    if (shape === "other base") b.bingeGroup = "another.invalid|1080p|WEB-DL";
    if (shape === "stale height") { b.bingeGroup = "aggregate.invalid|2160p|WEB-DL"; a.bingeGroup = b.bingeGroup + "|English"; }
    if (shape === "foreign group") { a.bingeGroup = formatGroup; b.bingeGroup = formatGroup + "|French"; }
    if (shape === "no filename") { delete b.filename; delete next.description; next.url = next.url.replace(/\/Harbour.*$/, "/opaque"); }
    if (shape === "unnamed group") { a.bingeGroup = "|1080p|WEB-DL|English"; b.bingeGroup = "|1080p|WEB-DL"; }
    if (shape === "hash") { b.bingeGroup = "torrentio|" + "a".repeat(40); a.bingeGroup = b.bingeGroup + "|English"; }
    if (shape === "changed audio") b.bingeGroup = formatGroup + "|Spanish";
    if (shape === "weak group") { b.bingeGroup = "release"; a.bingeGroup = "release|English"; }
    if (shape === "no grade") { b.bingeGroup = "aggregate.invalid|1080p"; a.bingeGroup = b.bingeGroup + "|English"; }
    if (shape === "two groups") a.bingeGroup += "|Other";
    if (["no team", "another season", "another show"].includes(shape)) {
      const file = shape === "no team" ? b.filename.replace("-Group", "") : shape === "another season" ?
        b.filename.replace("S01", "S02") : b.filename.replace("Harbour", "Other");
      next.url = next.url.replace(b.filename, file);
      next.description = b.filename = file;
    }
    const last = ["foreign group","explicit foreign","changed audio"].includes(shape);
    assert.equal((await fromFormat(t, first, [next]))?.url, last ? next.url : undefined);
  });
}
for (const shape of ["HP", "HPb", "HPc", "HPd", "new redirect", "new auth", "new host", "new path", "new target",
  "wrong episode", "duplicate file", "duplicate pack", "same member", "selector conflict", "incomplete", "unpaired"]) {
  test("permanent provider file selectors must stay on the same witnessed endpoint (" + shape + ")", async t => {
    const entry = n => {
      const item = formattedEpisode(n);
      const usenet = shape === "HPc";
      const pack = shape === "HPd" ? "7" + n : "77";
      item.url = "https://provider.invalid/v1/api/" + (usenet ? "usenet" : "torrents") +
        "/requestdl?token=test&" + (usenet ? "usenet" : "torrent") + "_id=" + pack + "&file_id=" + (shape === "HPd" ? 0 : n);
      if (shape === "HPb") item.url += "&redirect=true";
      return item;
    };
    const first = entry(1), next = entry(shape === "wrong episode" ? 3 : 2);
    if (shape === "new redirect") next.url += "&redirect=true";
    if (shape === "new auth") next.url = next.url.replace("test", "new");
    if (shape === "new host") next.url = next.url.replace("provider", "another");
    if (shape === "new path") next.url = next.url.replace("torrents", "usenet");
    if (shape === "new target") next.url += "&url=https%3A%2F%2Fother.invalid";
    if (shape === "duplicate file") next.url += "&file_id=3";
    if (shape === "duplicate pack") next.url += "&torrent_id=4";
    if (shape === "same member") next.url = first.url;
    if (shape === "selector conflict") next.url += "&episode=3&season=1";
    if (shape === "incomplete") next.url = next.url.replace("torrent_id=77&", "");
    if (shape === "unpaired") first.url = formattedEpisode(1).url;
    const play = await fromFormat(t, first, [next]);
    assert.equal(play?.url, shape.startsWith("HP") ? next.url : undefined);
  });
}
for (const mode of ["Next", "drawer", "My audio"]) for (const shape of ["BP", "HI", "HK", "IH", "II"]) {
  test("described episode still matches its number and title (" + mode + ", " + shape + ")", async t => {
    const file = n => {
      const row = shape === "BP" ? reviewFile("Harbour.S01E0" + n + ".Let.It.Go." + reviewTail) :
        shape === "IH" || shape === "II" ? reviewFile(reviewCases[shape === "IH" ? "YA" : shape](n)) : reviewVariation(shape, n);
      row.description = row.behaviorHints.filename + "\n👤 27 💾 1.41 GB ⚙️ Index";
      return row;
    };
    const next = file(2);
    const play = await fromFormat(t, file(1), [file(3), next], mode, false);
    assert.equal(play?.url, next.url);
    assert.deepEqual(play.options.fallbacks, [next.url]);
  });
}

function perFileUpload(n, token, tail = "", title = "Harbour") {
  const hash = token.repeat(40);
  const filename = title + ".S01E0" + n + ".1080p.WEB-DL" + tail + ".mkv";
  return { name:"[TB+] Comet 1080p",
    url:"https://links.invalid/config/playback/" + hash + "/1/null/null/" + filename,
    behaviorHints:{ filename, bingeGroup:"comet|" + hash, videoSize:1_500_000_000 } };
}
for (const mode of ["prepared", "Next", "drawer", "My audio"]) for (const heard of ["", "en"]) {
  for (const scenario of ["plain", "language", "mixed", "foreign", "other upload", "same suffix", "identified team"]) {
    test("uncredited upload follows the numbered member (" + mode + ", " + (heard || "unknown") + ", " + scenario + ")", async t => {
      const tag = scenario === "identified team" ? ".HEVC-Crew" : "";
      const first = perFileUpload(1,"a",tag), exact = perFileUpload(2,"b",tag);
      const english = perFileUpload(2,"c",".English" + tag), french = perFileUpload(2,"d",".French" + tag);
      const mixed = perFileUpload(2,"e",".MULTi" + tag);
      const wanted = mode === "My audio" ? "en" : heard;
      const [rows, expected] = {
        plain: [[exact], exact],
        language: [[english], english],
        mixed: [[mixed], mixed],
        foreign: [[french], wanted ? undefined : french],
        "other upload": [[perFileUpload(2,"f","-Others"), perFileUpload(3,"b"), perFileUpload(2,"c","","Harbour.1997")], undefined],
        "same suffix": [[french,english,exact], exact],
        "identified team": [[french,english,exact], wanted ? english : exact],
      }[scenario];
      globalThis.detailSettings = { preferredAudioOnly:mode === "My audio", audioLang:wanted };
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [first] : rows))]);
      await watchEpisode(newHost(),1);
      const start = f.played[0].options;
      start.onSourceOutcome(first.url,{kind:"played",width:1920,height:1080},{language:heard,current:()=>true});
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else if (mode === "Next") start.onNextEpisode();
      else {
        start.onPrepareNextEpisode(); await flush();
        assert.equal(await start.onPreloadNextEpisode(),null);
        start.onNextEpisode("eof");
      }
      await flush();
      assert.equal(f.played[1]?.url,expected?.url);
      if (tag && wanted) assert.deepEqual(f.played[1].options.fallbacks,
        (mode === "My audio" ? [english,exact] : [english,exact,french]).map(row => row.url));
    });
  }
}

for (const [prefix, provider] of [["Z", "torrentio"], ["ZZ", "comet|torbox"]]) {
  for (const audio of ["", ".English"]) for (const mode of ["prepared", "drawer", "cold", "refreshed"]) {
    for (const scenario of ["A", "G", "H", "grade first", "grade first mixed", "badge only", "badge only mixed", "URL only", "URL only mixed"]) {
      const name = scenario.length === 1 ? prefix + scenario : provider + ", " + scenario;
      test("rotating release " + name + " (" + (audio || "no language") + ", " + mode + ")", async t => {
        const release = (n, id, changed = false, team = "Group") => {
          const grade = changed ? "BluRay.REMUX" : "WEB-DL";
          const tags = scenario.startsWith("badge") ? "2160p" : scenario.length === 1 ? "2160p." + grade : grade + ".2160p";
          const file = "Harbour.S01E0" + n + "." + tags + audio + ".HEVC-" + team + ".mkv";
          const row = reviewFile(file, id + "/" + file);
          row.behaviorHints.bingeGroup = provider + "|" + (id + "a").repeat(20);
          if (scenario.startsWith("badge")) row.name += " " + grade;
          if (scenario.startsWith("URL")) delete row.behaviorHints.filename;
          return row;
        };
        const first = release(1, 1), team = release(2, 2, false, "Others"), remux = release(2, 3, true), same = release(2, 4);
        const mixed = scenario === "H" || scenario.endsWith("mixed");
        const matches = mixed ? [team, remux, same] : [scenario === "A" ? team : remux];
        const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [first] :
          mode === "refreshed" && !f.refreshes.length ? [] : matches))]);
        t.after(() => closeDetail());
        await watchEpisode(newHost(), 1);
        const start = episodeFrame(f, 0, "en");
        if (mode === "prepared") {
          start.onPrepareNextEpisode(); await flush();
          assert.equal((await start.onPreloadNextEpisode())?.url, mixed ? same.url : undefined);
        }
        if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
        else start.onNextEpisode("eof");
        await flush();
        assert.equal(f.played[1]?.url, mixed ? same.url : undefined);
        if (mixed) assert.deepEqual(f.played[1].options.fallbacks, [same.url]);
        else assert.ok(currentHost.querySelector('[data-action="play-stream"]'));
      });
    }
  }
}

for (const language of ["", "English"]) for (const scenario of ["grade", "team", "mixed"]) {
  test("rotating release cold direct recheck (" + (language || "no language") + ", " + scenario + ")", async t => {
    // Files without a trailing team can only use the separately witnessed EOF path.
    const candidate = (n, hash, grade, team = "Joy") => {
      const row = episodeLink(n, hash, "file-" + hash, language, "2160p x264 10bit " + team);
      const filename = row.behaviorHints.filename.replace("(2160p", grade + " (2160p");
      row.url = "https://media.invalid/" + hash + "/" + encodeURIComponent(filename);
      row.description = row.behaviorHints.filename = filename;
      return row;
    };
    const from = candidate(1,"a","WEB-DL"), remux = candidate(2,"b","BluRay.REMUX");
    const other = candidate(2,"c","WEB-DL","Others"), same = candidate(2,"d","WEB-DL");
    const matches = scenario === "mixed" ? [other, remux, same] : [scenario === "team" ? other : remux];
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [from] : f.refreshes.length ? matches : []))]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f, 0, "en");
    start.onMainEnglish(from.url, { width:3840, height:2160, current:() => true });
    start.onNextEpisode("eof"); await flush();
    assert.deepEqual(f.refreshes, ["tt7:1:2"]);
    assert.equal(f.played[1]?.url, scenario === "mixed" ? same.url : undefined);
  });
}
for (const style of ["dashed", "tight", "resolution note", "size note", "size unit", "Direct Download", "The Pack", "The Pack unknown", "episode range",
  "new download", "misleading download", "technical conflict", "direct to peer", "explicit foreign audio", "title range"]) {
  test("a filename separator is not an episode range (" + style + ")", async t => {
    const entry = n => {
      const number = "S01E0" + n;
      let file = reviewName(n);
      if (style === "dashed") file = "Harbour - " + number + " - " + reviewTail;
      if (style === "tight") file = "Harbour." + number + "-" + reviewTail;
      if (style === "episode range" && n === 2) file = "Harbour." + number + "-03." + reviewTail;
      if (style === "The Pack") file = "Harbour." + number + ".The.Pack.WEB-DL.English.HEVC-Group.mkv";
      if (style === "The Pack unknown") file = "Harbour." + number + ".The.Pack.WEB-DL.HEVC-Group.mkv";
      const item = reviewFile(file);
      if (style === "The Pack unknown") item.name = "[RD+]";
      if (style === "Direct Download" || (style === "new download" && n === 2)) item.description = "Direct Download";
      if (style === "misleading download" && n === 2) item.description = "Direct Download\n[RD download]";
      if (style === "resolution note") item.description = "Harbour " + number + " - 2160p";
      if (style === "size note") item.description = "Harbour " + number + " - 3.1 GB";
      if (style === "size unit") item.description = "Harbour " + number + " - 3200 MB";
      if (style === "technical conflict" && n === 2) item.description = "Harbour " + number + " - 1080p";
      if (style === "title range" && n === 2) item.description = "Harbour " + number + " - 03";
      if (style === "direct to peer" && n === 2) item.name = "[RD+] 4K P2P";
      if (style === "explicit foreign audio" && n === 2) item.description = "French Audio Only";
      return item;
    };
    const accepted = ["dashed","tight","resolution note","size note","size unit","Direct Download","new download","The Pack","The Pack unknown",
      "explicit foreign audio"].includes(style);
    const f = fixture(id => [addon("a", entry(id.endsWith(":1") ? 1 : 2))]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    start.onPrepareNextEpisode(); await flush();
    if (!accepted || style === "Direct Download" || style === "new download") assert.equal(await start.onPreloadNextEpisode(), null);
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played[1]?.url, accepted ? entry(2).url : undefined);
  });
}
function reviewVariation(shape, n) {
  const titles = { HE:"What?", HF:"100%", HG:"Hit #1", HH:"Emergency", HI:"3 Days",
    HJ:"To.Eternity", HK:"012 - The Storm", HL:"2019", "The French Connection":"The French Connection" };
  const file = reviewName(n);
  if (shape === "HA") return reviewFile(file.replace("Harbour", n === 1 ? "Greys.Anatomy" : "Grey's.Anatomy"));
  if (shape === "HB" || shape === "territory") return reviewFile(n === 1 ? file : file.replace("Harbour", shape === "HB" ? "Harbour.2019" : "Harbour.US"));
  if (titles[shape] && n === 2) {
    if (shape === "HL") return reviewFile("Harbour - 2019 - S01E02 - " + reviewTail);
    const dash = ["HH","HI","HK"].includes(shape);
    return reviewFile((dash ? "Harbour - S01E02 - " : "Harbour.S01E02.") + titles[shape] + "." + reviewTail);
  }
  if (shape === "HM" && n === 2) return reviewFile("[Crew] Harbour S01E02 [E5B2C3D4] " + reviewTail);
  const item = reviewFile(file);
  const description = {
    HC:"WEB-DL - " + (n + 2) + ".1 GB", HD:"Audio - 5.1", HW:"🎬 Harbour (2019) S01E0" + n,
    HX:"Episode: S01E0" + n, HY:"Harbour.S01-S05.COMPLETE." + reviewTail + "\n" + file,
    HZ:"Harbour.S01E01-E10." + reviewTail + "\n" + file, IA:"📦 Season Pack\n" + file,
    IB:"It's Always Sunny in Philadelphia\n3.1 GB", IC:"La Casa de Papel\n3.1 GB",
    ID:"Subs FR", "subs icon":"💬 FR", "title text":"Harbour S01E0" + n + " - Let It Go",
    "French story":"Harbour S01E0" + n + " - The French Connection",
    "technical description":"HEVC - 10 bit - 60 fps", "seed count":"Seeders - 120",
  };
  if (description[shape]) item.description = description[shape];
  if (shape === "HN") item.url = item.url.replace("/d/A/", "/3f2a91bc-e4c1-4c1d-9a7e-0b1c2d3e4f5" + n + "/");
  if (shape === "HO") item.url = item.url.replace("/d/A/", "/resolve/realdebrid/KEY/e5b2c3d4e5f60718293a4b5c6d7e8f901234567" + n + "/null/0/");
  if (shape === "HQ") item.url += "?name=Harbour";
  if (shape === "HR") item.url += "?fileIdx=" + n;
  if (shape === "HS") item.url += "?redirect=true";
  if (shape === "HT") item.url += "?response-content-disposition=" + encodeURIComponent('attachment; filename="' + file + '"');
  if (shape === "HU") item.url = item.url.replace("/d/", "/fr/");
  if (shape === "HV") item.url = item.url.replace(file, "S01E0" + n + ".2160p.mkv");
  if (shape === "IF" || shape === "empty header") item.behaviorHints.proxyHeaders = shape === "IF" ? {} : null;
  if (shape === "IG") item.behaviorHints.filename = "/" + file;
  if (shape === "spaces") item.url = item.url.replace(file, file.replaceAll(".", " ").replace(" mkv",".mkv"));
  if (shape === "store") return reviewFile(file.replace("WEB-DL.HEVC", "iT.WEB.H265"));
  if (shape === "display title") {
    item.behaviorHints.filename = file.replace("Harbour", "Law.and.Order");
    item.url = item.url.replace(file, item.behaviorHints.filename);
    item.description = "Law & Order S01E0" + n;
  }
  return item;
}
for (const shape of ["HA","HB","HC","HD","HE","HF","HG","HH","HI","HJ","HK","HL","HM","HN","HO","HQ","HR",
  "HS","HT","HU","HV","HW","HX","HY","HZ","IA","IB","IC","ID","IF","IG","territory","spaces",
  "empty header","subs icon","title text","French story","The French Connection","technical description","seed count","store","display title"]) {
  test("labelled release variation checks the verified edition (" + shape + ")", async t => {
    const from = reviewVariation(shape, 1), next = reviewVariation(shape, 2);
    const f = fixture(id => [addon("a", id.endsWith(":1") ? from : next)]);
    const audio = shape === "IC" ? "es" : "en";
    globalThis.detailSettings = { audioLang:audio, preferredAudioOnly:true };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f, 0, audio);
    start.onPrepareNextEpisode(); await flush();
    if (["HO","HS","HR"].includes(shape)) assert.equal(await start.onPreloadNextEpisode(), null);
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played[1]?.url, shape === "territory" ? undefined : next.url);
    assert.deepEqual(f.refreshes, shape === "territory" ? [series.videos[1].id] : []);
  });
}
const reviewCases = {
  YA: n => "[Crew]_Harbour_-_0" + n + "_[2160p][HEVC].mkv",
  YB: n => "Harbour.-.0" + n + "." + reviewTail,
  YC: n => "Harbour.10" + n + "." + reviewTail,
  YD: n => "Harbour.Cap.10" + n + "." + reviewTail,
  YE: n => "Harbour 0" + n + " 2160p WEB-DL HEVC-Group.mkv",
  YF: n => "[Crew][Harbour][0" + n + "][2160p][HEVC].mkv",
  YG: n => "[Crew] Harbour - 0" + n + "v2 [2160p][HEVC].mkv",
  YH: n => "Harbour.S01.0" + n + "." + reviewTail,
  YI: n => "Harbour.Folge." + n + "." + reviewTail,
  YJ: n => "Harbour.Part." + n + "." + reviewTail,
  YK: n => "Harbour.0" + n + "of06." + reviewTail,
  II: n => "[Crew] Harbour - 0" + n + " [2160p][HEVC].mkv",
  IJ: n => "Harbour.1x0" + n + "." + reviewTail,
};
for (const [shape, file] of Object.entries(reviewCases)) for (const mode of ["Next", "drawer", "My audio"]) {
  test("a correlated episode number must match before ranking or reading (" + shape + ", " + mode + ")", async t => {
    globalThis.detailSettings = { preferredAudioOnly: mode === "My audio" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    const from = reviewFile(file(1)), bad = reviewFile(file(3)), good = reviewFile(file(2));
    bad.name += " English";
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [from] : [bad, good]))]);
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      start.onPrepareNextEpisode(); await flush();
      const offer = await start.onPreloadNextEpisode();
      if (offer) assert.equal(offer.url, good.url);
      start.onNextEpisode("eof");
    }
    await flush();
    assert.equal(f.played[1]?.url, good.url);
    assert.deepEqual(f.played[1].options.fallbacks, [good.url]);
  });
}

for (const shape of ["YL", "YM", "YN", "YO", "YP", "YQ", "YR", "YS", "repeated signed links", "P2P cached", "lower", "lower path",
  "new per-file namespace", "unknown per-file service", "changed year", "changed territory", "folder",
  "wrong file index", "changed selector", "wrong disposition", "two selectors", "conflicting label"]) {
  test("never repurpose a conflicting file as episode two (" + shape + ")", async t => {
    const first = reviewFile(reviewName(1)), next = reviewFile(reviewName(2));
    const opaque = id => ({ name:"Server 4K", url:"https://addon.invalid/play/k-" + id, behaviorHints:{ bingeGroup:"edition" } });
    const listing = [next];
    if (shape === "YL") for (const [row, n] of [[first,1],[next,3]]) {
      row.url = "https://addon.invalid/play/tt7:1:" + n;
      row.behaviorHints.filename = "Harbour." + reviewTail;
    }
    if (shape === "YM" || shape === "YN") {
      Object.assign(next, reviewFile("Harbour.S01E02." + (shape === "YM" ? "SAMPLE." : "Trailer.") + reviewTail));
      next.behaviorHints.videoSize = 45_000_000;
    }
    if (shape === "YO") Object.assign(next, reviewFile("Other.Movie.2022." + reviewTail));
    if (shape === "YP") { Object.assign(first, opaque("a")); listing.splice(0, 1, ...["a","b","c"].map(opaque)); }
    if (shape === "repeated signed links") {
      Object.assign(first, opaque("a?token=before"));
      listing.splice(0, 1, ...["a","b","c"].map(id => opaque(id + "?token=after")));
    }
    if (shape === "YQ") next.url = "https://192-168-1-5.519b6502d940.stremio.rocks:12470/" + "a".repeat(40) + "/1";
    if (shape === "YR") next.name = "[P2P] 4K";
    if (shape === "P2P cached") next.name += " P2P";
    if (shape === "YS") next.url = "https://stream.invalid/stream?link=" + "a".repeat(40) + "&index=1";
    if (shape === "lower") Object.assign(next, reviewFile(reviewName(2).replace("2160p","1080p")), { name:"[RD+] 2160p" });
    if (shape === "lower path") next.url = next.url.replace("2160p","720p");
    if (shape === "conflicting label") next.description = "2160p WEB-DL / 720p";
    if (shape.includes("per-file")) {
      first.behaviorHints.bingeGroup = "comet|tb|" + "a".repeat(40);
      next.behaviorHints.bingeGroup = (shape.startsWith("new") ? "other|tb|" : "comet|rd|") + "b".repeat(40);
    }
    if (shape.startsWith("changed ") && shape !== "changed selector") {
      const year = shape === "changed year";
      Object.assign(first,reviewFile(reviewName(1).replace("Harbour", year ? "Harbour.2019" : "Harbour.UK")));
      Object.assign(next,reviewFile(reviewName(2).replace("Harbour", year ? "Harbour.2021" : "Harbour.US")));
    }
    if (shape === "folder") next.url = next.url.replace("/A/", "/Other.S01E02/");
    if (shape === "wrong file index") { next.fileIdx = 2; next.url += "?fileIdx=3"; }
    if (shape === "changed selector" || shape === "two selectors") {
      first.url = "https://api.invalid/requestdl?token=k&torrent_id=77&file_id=1";
      next.url = first.url.replace("file_id=1", "file_id=2");
      next.url = shape === "changed selector" ? next.url.replace("77", "88") : next.url + "&file_id=3";
    }
    if (shape === "wrong disposition") next.url += "?response-content-disposition=" + encodeURIComponent('attachment; filename="' + reviewName(3) + '"');
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [first] : listing))]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    start.onPrepareNextEpisode(); await flush();
    assert.equal(await start.onPreloadNextEpisode(), null);
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played.length, 1);
  });
}

for (const shape of ["IK","IL","IM","IN","HP","id","f"]) for (const mode of ["Next", "drawer", "My audio"]) {
  test("keep the same route for a corroborated file change (" + shape + ", " + mode + ")", async t => {
    globalThis.detailSettings = { preferredAudioOnly: mode === "My audio" };
    t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
    const row = (n, i = 0) => {
      const file = ["IM","IN"].includes(shape) ? reviewName(n).replace("HEVC", "English.HEVC") : reviewName(n);
      const entry = reviewFile(file);
      if (shape.startsWith("I")) entry.behaviorHints.bingeGroup =
        (["IK","IM"].includes(shape) ? "torrentio|" : "comet|torbox|") + (n + "a").repeat(20);
      if (shape === "HP") entry.url = "https://api.invalid/v1/api/torrents/requestdl?token=k&torrent_id=77&file_id=" + n;
      if (shape === "id") entry.url = "https://media.invalid/stream?id=k" + n + i;
      if (shape === "f") entry.url = "https://addon.invalid/download?token=k&f=8" + n;
      return entry;
    };
    const first = row(1), matches = shape === "id" ? [row(2),row(2,1),row(2,2)] : [row(2)];
    const f = fixture(id => [addon("a", ...(id.endsWith(":1") ? [first] : matches))]);
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      start.onPrepareNextEpisode(); await flush();
      if (!shape.startsWith("I")) assert.equal(await start.onPreloadNextEpisode(), null);
      start.onNextEpisode("eof");
    }
    await flush();
    assert.equal(f.played[1]?.url, matches[0].url);
    assert.deepEqual(f.played[1].options.fallbacks, matches.map(row => row.url));
    assert.deepEqual(f.refreshes, []);
  });
}
for (const change of ["new proxy", "new destination", "new password", "changed proxy", "wrong episode",
  "nested proxy", "action", "private", "no filename", "new peer", "extra key", "direct to HTTP", "private HTTP",
  "unidentified HTTP", "different HTTP release", "HTTP to loopback", "different title", "multiple destinations"]) {
  test("a same proxy or selected public HTTP release cannot authorize " + change, async t => {
    const first = releaseMember(1), next = releaseMember(2);
    const direct = next.url;
    if (change.includes("HTTP")) {
      if (change !== "direct to HTTP") first.url = first.url.replace("https:", "http:");
      next.url = next.url.replace("https://media", "http://another");
      if (change === "private HTTP") next.url = next.url.replace("another.invalid", "office.local");
      if (change === "HTTP to loopback") next.url = next.url.replace("another.invalid", "127.0.0.1");
      if (change === "unidentified HTTP") { delete next.behaviorHints.filename; next.url = "http://another.invalid/play/abc"; }
      if (change === "different HTTP release") next.behaviorHints.bingeGroup = "other";
    } else {
      if (change !== "new proxy") first.url = proxy(1);
      next.url = proxy(2);
      if (change === "new destination") next.url = next.url.replace("cdn.invalid", "other.invalid");
      if (change === "new password") next.url += "changed";
      if (change === "changed proxy") next.url = next.url.replace("proxy.invalid", "other.invalid");
      if (change === "wrong episode") next.url = proxy(3);
      if (change === "nested proxy") next.url = proxy(2, "stream?d=" + encodeURIComponent(direct));
      if (change === "action") next.url = proxy(2, "resolve/key/" + next.behaviorHints.filename);
      if (change === "private") next.url = next.url.replace("cdn.invalid", "127.0.0.1");
      if (change === "no filename") next.url = proxy(2, "x/abc");
      if (change === "new peer") next.url = proxy(2, "x/download.torrent");
      if (change === "extra key") next.url += "&target=https://unrelated.invalid";
      if (change === "different title") next.url = next.url.replace("Harbour", "Another");
      if (change === "multiple destinations") next.url += "&d=" + encodeURIComponent(direct);
    }
    const f = fixture(id => [addon("a", id.endsWith(":1") ? first : next)]);
    t.after(() => closeDetail());
    await watchEpisode(newHost(), 1);
    const start = episodeFrame(f);
    start.onPrepareNextEpisode(); await flush();
    assert.equal(await start.onPreloadNextEpisode(), null);
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played.length, 1);
  });
}

function namedSuccessor(n, kind, host, brand, group, level = "1080p", grade = "WEB-DL") {
  const file = "Harbour.S01E0" + n + "." + level + "." + grade + ".H.264-Group.mkv";
  const path = kind === "playback" ? "api/v1/debrid/playback/config/-/FHBlQSm" + n : "f/" + n;
  const behaviorHints = { filename:file };
  if (group !== undefined) behaviorHints.bingeGroup = group;
  return { name:brand + level, url:"https://" + host + ".invalid/" + path + "/" + file, behaviorHints };
}

for (const [left,right] of [[undefined,"edition"],["   ","edition"],["edition",undefined],["edition"," "],
  [undefined,undefined],["edition","edition"]]) for (const before of ["direct","playback"]) for (const after of ["direct","playback"]) {
  for (const mode of ["Next","prepared","jump","labelled"]) {
    test("named successor follows the release (" + [left ?? "-",right ?? "-",before,after,mode].join(",") + ")", async t => {
      const destination = mode === "jump" ? 3 : 2;
      const make = (n,route,group) => namedSuccessor(n,route,"cdn"+n,"[RD+] ",group);
      const first = make(1,before,left), next = make(destination,after,right), wrong = make(4,after,right);
      if (mode === "labelled") {
        first.name += " English"; next.name += " English"; wrong.name += " English";
        globalThis.detailLocal = {hideUnknownAudio:true};
        globalThis.detailSettings = {preferredAudioOnly:true,audioLang:"en"};
      }
      t.after(() => { closeDetail(); globalThis.detailLocal = {}; globalThis.detailSettings = {}; });
      const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [wrong,next]))]);
      await watchEpisode(newHost(),1);
      const {url,options} = f.played[0];
      options.onSourceOutcome(url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>true});
      if (mode === "jump") options.browse.play(options.browse.episodes()[2]);
      else if (mode === "prepared") {
        options.onPrepareNextEpisode(); await flush();
        if (after === "playback") assert.equal(await options.onPreloadNextEpisode(),null);
        options.onNextEpisode("eof");
      } else options.onNextEpisode();
      await flush();
      assert.equal(f.played[1]?.url,next.url);
    });
  }
}
for (const mode of ["Next","automatic"]) for (const control of ["direct","Usenet","higher grade","higher picture","different service",
  "source class","other team","foreign only","strict foreign","labelled unknown","labelled French","other group",
  "replayed","stale","lower resolution","lower grade","hidden duplicate","incomplete reply","dead","invalid owner","ambiguous",
  "ambiguous title","no team","anonymous","private","port","credential","untrusted action","link selector","lookalike","worse file",
  "mismatched member","headers","expired","preload private","raw peer","role only","other series","recent owner","new filename only"]) {
  test("named successor keeps playback safeguards (" + mode + ", " + control + ")", async t => {
    const brand = control === "direct" ? "" : control === "Usenet" ? "Usenet " : "[RD+] ";
    const first = namedSuccessor(1,"direct","before",brand,undefined);
    const next = namedSuccessor(2,"playback","after",brand,"edition",control === "higher picture" ? "2160p" : "1080p",
      control === "higher grade" ? "BluRay.REMUX" : "WEB-DL");
    const target = addon("a",next);
    const change = (a,b) => {
      next.url = next.url.replace(a,b);
      next.behaviorHints.filename = next.behaviorHints.filename.replace(a,b);
    };
    switch(control) {
      case "different service": next.name = "[TB+] 1080p"; break;
      case "source class": next.name = "1080p"; break;
      case "other team": change("-Group","-Someone"); break;
      case "strict foreign": case "foreign only": next.description = "Audio: French"; break;
      case "labelled unknown": case "labelled French":
        first.name += " English"; if (control === "labelled French") next.name += " French"; break;
      case "other group": first.behaviorHints.bingeGroup = "other"; break;
      case "replayed": first.behaviorHints.videoHash = next.behaviorHints.videoHash = "0123456789abcdef"; break;
      case "lower resolution": change("1080p","720p"); next.name = "[RD+] 720p"; break;
      case "lower grade": change("WEB-DL","WEBRip"); break;
      case "hidden duplicate": target.streams.push({...next,description:"Audio: French"}); break;
      case "incomplete reply": target.incompleteIdentity = true; break;
      case "dead": next.name = "[RD download] 1080p"; break;
      case "invalid owner": target.transportUrl = "b"; break;
      case "ambiguous": target.streams.push({...next,behaviorHints:{...next.behaviorHints,bingeGroup:"other"}}); break;
      case "ambiguous title": change("Harbour","Harbour.UK"); break;
      case "no team": change("-Group",""); break;
      case "anonymous": delete next.behaviorHints.filename; next.url = "https://after.invalid/abcdef"; break;
      case "private": next.url = next.url.replace("after.invalid","127.0.0.1"); break;
      case "port": next.url = next.url.replace("after.invalid","after.invalid:8443"); break;
      case "credential": next.url = next.url.replace("after.invalid","user@after.invalid"); break;
      case "untrusted action": next.url = next.url.replace("api/v1/debrid/playback","unknown/resolve"); break;
      case "link selector": next.url += "?file_id=3"; break;
      case "lookalike": next.url = next.url.replace("api/v1/debrid/playback","unknown/playback"); break;
      case "worse file": change("WEB-DL","CAM"); break;
      case "mismatched member": next.url = next.url.replace("E02","E03"); break;
      case "headers": next.behaviorHints.proxyHeaders = {request:{"User-Agent":"synthetic"}}; break;
      case "expired": next.url = "https://after.invalid/files/"+next.behaviorHints.filename+"?expires=100"; break;
      case "preload private": next.url = "https://after.local/files/"+next.behaviorHints.filename; break;
      case "raw peer": delete next.url; next.infoHash = "d".repeat(40); next.fileIdx = 0; break;
      case "role only": next.description = "Audio description only"; break;
      case "other series": change("Harbour","Another"); break;
      case "new filename only": delete next.behaviorHints.filename; break;
    }
    globalThis.detailLocal = {hideUnknownAudio:control.startsWith("labelled")};
    globalThis.detailSettings = {audioLang:"en",preferredAudioOnly:control.startsWith("labelled") ||
      control === "strict foreign" || control === "hidden duplicate"};
    const f = fixture(id => id.endsWith(":1") ? [addon("a",first)] : [target]);
    t.after(() => {closeDetail(); globalThis.detailLocal = {}; globalThis.detailSettings = {};});
    await watchEpisode(newHost(),1);
    const {url,options} = f.played[0];
    options.onSourceOutcome(url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>control !== "stale"});
    if (control === "recent owner") f.account++;
    options.onNextEpisode(mode === "automatic" ? "eof" : undefined);
    await flush();
    const positive = ["direct","Usenet","higher grade","higher picture","foreign only","new filename only"].includes(control);
    assert.equal(f.played[1]?.url,positive ? next.url : undefined);
  });
}

for (const mode of ["direct","previous","jump","season edge","handoff","mixed audio","withdrawn autoplay"]) {
  test("named successor rechecks the exact watched file for " + mode, async t => {
    const prior = mode === "previous" ? 2 : mode === "season edge" ? 3 : 1;
    const target = mode === "previous" ? 1 : mode === "jump" ? 3 : mode === "season edge" ? 1 : 2;
    const first = releaseMember(prior,"",{path:"api/v1/debrid/playback/config/-/FHBlQSm"});
    const right = releaseMember(target), language = releaseMember(target,"French."), other = releaseMember(target,"",{team:"-Other"});
    delete first.behaviorHints.bingeGroup;
    for (const row of [right,language,other]) {
      row.url = row.url.replace("media.invalid","later.invalid");
      if (mode === "season edge") {
        row.url = row.url.replace("S01","S02");
        row.behaviorHints.filename = row.behaviorHints.filename.replace("S01","S02");
      }
    }
    if (mode === "mixed audio") right.description = "Audio: Multi";
    if (mode === "handoff") right.description = "Audio: English";
    if (mode === "direct") first.url = first.url.replace("api/v1/debrid/playback/config/-/FHBlQSm","files");
    const rows = [language,other,right];
    const f = fixture(id => [addon("a",...(id === "tt7:1:"+prior ? [first] : rows))]);
    if (mode === "season edge") f.meta = async () => ({...series,videos:[...series.videos,{id:"tt7:2:1",season:2,episode:1,title:"Pilot"}]});
    t.after(() => { closeDetail(); globalThis.detailSettings = {}; });
    globalThis.detailSettings = {preferredAudioOnly:false};
    await watchEpisode(newHost(),prior);
    const options = episodeFrame(f,0,"en");
    if (mode === "previous") options.browse.play(options.browse.previous());
    else if (mode === "jump") options.browse.play(options.browse.episodes()[2]);
    else {
      options.onPrepareNextEpisode(); await flush();
      assert.equal(await options.onPreloadNextEpisode(),null,"metadata may be prepared but no new media read");
      if (mode === "withdrawn autoplay") f.checksRetired = true;
      options.onNextEpisode("eof");
    }
    await flush();
    if (mode === "withdrawn autoplay") return assert.equal(f.played.length,1);
    assert.equal(f.played[1]?.url,right.url);
    assert.deepEqual(f.played[1].options.fallbacks,[right.url,language.url]);
    assert.equal(f.played[1].options.continuity.audioFallback?.(language.url),"last");
  });
}


function episodeWord(n,route,word,level = "1080p",label = "") {
  const height = /^(?:4k|8k|2160)/i.test(level) ? 2160 : 1080;
  const item = formattedEpisode(n,{route,height,label});
  const raw = item.behaviorHints.filename;
  const file = raw.replace(height+"p", (word ? word+"." : "")+level);
  item.behaviorHints.filename = file;
  item.url = item.url.replace(raw,encodeURIComponent(file));
  item.description = item.description.replace(raw,file);
  return item;
}

for (const route of ["direct","playback","proxy"]) for (const mode of ["Next","drawer"]) {
  for (const [word,level] of [["Inside.The.Episode","1080p"],["The.Last.Episode","2160p"],
    ["The.Final.Ep","1080i"],["Episode","1080p"],["Ep","4K"],["Episode","8K"]]) {
    test("title before a picture label identifies one episode ("+[route,mode,word,level].join(", ")+")",async t=>{
      const from = episodeWord(1,route,""), right = episodeWord(2,route,word,level), wrong = episodeWord(3,route,word,level);
      const play = await fromFormat(t,from,[wrong,right],mode,route !== "direct");
      assert.equal(play?.url,right.url);
      assert.deepEqual(play.options.fallbacks,[right.url]);
    });
  }
  for (const word of ["Ep.03","Episode.1080","Ep.720","Episode 1080 [1080p]","Episode.1111p","Episode.1080pE03","E.1080p","Episode.1080p.Ep.03"]) {
    test("title with a second chapter still conflicts ("+[route,mode,word].join(", ")+")",async t=>{
      const play = await fromFormat(t,episodeWord(1,route,""),[episodeWord(2,route,word)],mode,route !== "direct");
      assert.equal(play?.url,undefined);
    });
  }
}

for (const mode of ["manual","labelled","unlabelled","no group","retired","protected"]) {
  for (const shape of ["current title","next title","denied"]) {
    test("episode word belongs to the named title ("+mode+", "+shape+")",async t=>{
      const current = episodeWord(1,"direct",shape==="current title"?"The.Last.Episode":"","1080p","English");
      const candidate = episodeWord(2,mode==="no group"?"playback":"direct",
        shape==="current title"?"":shape==="next title"?"The.Last.Episode":"The.Last.Episode.1080","1080p",mode==="unlabelled"||mode==="protected"?"":"English");
      if(mode==="no group") delete current.behaviorHints.bingeGroup;
      if(mode==="protected") candidate.description+="\nAudio: French";
      if(mode==="labelled") {
        current.name = candidate.name = "[RD+] 1080p English";
        current.description = current.behaviorHints.filename;
        candidate.description = candidate.behaviorHints.filename;
        globalThis.detailLocal={hideUnknownAudio:true};
      }
      globalThis.detailSettings={audioLang:"en",preferredAudioOnly:["labelled","protected"].includes(mode)};
      const f=fixture(id=>[addon("a",id.endsWith(":1")?current:candidate)]);
      t.after(()=>{closeDetail();globalThis.detailLocal={};globalThis.detailSettings={};});
      await watchEpisode(newHost(),1);
      const {url,options}=f.played[0];
      options.onSourceOutcome(url,{kind:"played",width:1920,height:1080},
        {language:"en",current:()=>mode!=="retired"});
      options.onNextEpisode(mode==="manual"?undefined:"eof");await flush();
      assert.equal(f.played[1]?.url,["protected","retired"].includes(mode)||shape==="denied"?undefined:candidate.url);
    });
  }
}


for (const mode of ["automatic","labelled","drawer"]) for (const change of ["current","next","mislabelled","lower","matching"]) {
  test("picture labels in episode titles keep the source floor ("+mode+", "+change+")",async t=>{
    const first = episodeWord(1,"direct",change==="current"?"Inside.The.Episode":"");
    const target = episodeWord(2,"direct",change==="current"?"":"The.Final.Ep");
    first.name = target.name = "[RD+] 1080p English";
    if (change!=="matching") {
      const replace = text => change==="lower" ? text.replace("1080p","720p") : text.replace("WEB-DL","WEBRip");
      target.url = replace(target.url);
      target.behaviorHints.filename = replace(target.behaviorHints.filename);
      if (change==="mislabelled") target.name += " WEB-DL";
    }
    first.description = first.behaviorHints.filename;
    target.description = target.behaviorHints.filename;
    globalThis.detailLocal = {hideUnknownAudio:mode==="labelled"};
    const f = fixture(id=>[addon("a",id.endsWith(":1")?first:target)]);
    t.after(()=>{closeDetail();globalThis.detailLocal={};});
    await watchEpisode(newHost(),1);
    const {url,options} = f.played[0];
    options.onSourceOutcome(url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>true});
    if (mode==="drawer") options.browse.play(options.browse.episodes()[1]);
    else options.onNextEpisode("eof");
    await flush();
    assert.equal(f.played[1]?.url,change==="matching"?target.url:undefined);
  });
}


for (const mode of ["Next","drawer"]) for (const route of ["direct","playback","proxy"]) {
  for (const variation of ["all","mixed","unlabelled","other heard","other unknown","foreign only","missing prior","missing next","none"]) {
    test("episode order respects the heard language within each team ("+[mode,route,variation].join(", ")+")",async t=>{
      const make = (n,team,label,slot) => {
        const row = formattedEpisode(n,{route,team,label,code:"e.auth.K8abc"+slot});
        if (route === "direct") row.url = row.url.replace("/f"+n+"/","/f"+n+slot+"/");
        if (variation==="none" || variation===(n===1?"missing prior":"missing next")) delete row.behaviorHints.bingeGroup;
        return row;
      };
      const first = make(1,"Group","English",0), heard = make(2,"Group","English",1);
      const unknown = make(2,"Group",variation==="mixed"?"Multi":"",2);
      const alternative = make(2,"First","English",3), fallback = make(2,"Second","",4);
      const last = make(2,"Group","French",5);
      const missing = ["missing prior","missing next","none"].includes(variation);
      const skip = {"mixed":1,"unlabelled":1,"other heard":2,"other unknown":3,"foreign only":4}[variation] ?? 0;
      const rows = [heard,unknown,alternative,fallback,last].slice(skip);
      const expected = missing ? [heard,unknown,last] : rows;
      const result = await fromFormat(t,first,[...rows].reverse(),mode,route !== "direct");
      assert.equal(result?.url,expected[0].url);
      assert.deepEqual(result.options.fallbacks,expected.map(row=>row.url));
    });
  }
}

for (const mode of ["Next","drawer","My audio"]) for (const shape of ["absent","blank","other installation","changed origin",
  "different delivery","different team","lower grade","wrong episode","retired member","bad file","protected","duplicate"]) {
  test("a last main language on an ungrouped proxy keeps its original proofs ("+mode+", "+shape+")",async t=>{
    const first = formattedEpisode(1,{label:"English",code:"e.auth.first"});
    const row = formattedEpisode(shape==="wrong episode"?3:2,{label:"French",code:"e.auth.second",
      team:shape==="different team"?"First":"Group",grade:shape==="lower grade"?"WEBRip":"WEB-DL",
      route:shape==="different delivery"?"playback":"proxy"});
    if (shape==="blank") row.behaviorHints.bingeGroup = "   ";
    else delete row.behaviorHints.bingeGroup;
    if (shape==="changed origin") row.url=row.url.replace("aggregate.invalid","other.invalid");
    if (shape==="bad file") row.url=row.url.replace("S01E02","S01E03");
    if (shape==="protected") row.behaviorHints.proxyHeaders={request:{Accept:"*/*"}};
    const target = addon(shape==="other installation"?"b":"a",row);
    if (shape==="duplicate") target.streams.push({...row});
    globalThis.detailSettings={preferredAudioOnly:mode==="My audio",audioLang:"en"};
    const f=fixture(id=>id.endsWith(":1")?[addon("a",first)]:[target]);
    t.after(()=>{closeDetail();globalThis.detailSettings={};});
    await watchEpisode(newHost(),1);
    const {url,options}=f.played[0];
    options.onSourceOutcome(url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>true});
    if (shape==="retired member") f.account++;
    if (mode==="drawer") options.browse.play(options.browse.episodes()[1]);
    else options.onNextEpisode("eof");
    await flush();
    assert.equal(f.played[1]?.url,mode!=="My audio"&&["absent","blank","duplicate"].includes(shape)?row.url:undefined);
  });
}

for (const route of ["playback","proxy","direct"]) for (const mode of ["EOF","drawer","My audio"]) {
  test("Detail keeps the watched release across formatter folders (" + route + ", " + mode + ")", async t => {
    const first = formattedEpisode(1,{route}), right = formattedEpisode(2,{route});
    first.description = "📂 Harbour S01E01 ┈➤ " + first.behaviorHints.filename;
    right.description = "Harbour Season 1-9 S01-S09/Season 1/" + right.behaviorHints.filename;
    const heading = (code,heading) => {
      const row = formattedEpisode(2,{route,code});
      if (route === "direct") row.url = row.url.replace("/f2/","/" + code + "/");
      row.description = heading + " / " + right.behaviorHints.filename;
      return row;
    };
    const others = [formattedEpisode(2,{route,team:"Other"}),heading("dup1","Harbour S01E03"),heading("dup2","Harbour OVA")];
    const play = await fromFormat(t,first,[...others,right],mode,route !== "direct");
    assert.equal(play?.url,right.url);
    assert.ok(!play.options.fallbacks.includes(others[1].url));
  });
}

for (const route of ["playback","proxy"]) for (const mode of ["Next","drawer","My audio"]) {
  for (const scenario of ["foreign alone","foreign first","repeated title"]) {
    test("Detail ranks a labelled season under the exact series (" + route + ", " + mode + ", " + scenario + ")", async t => {
      const first = formattedEpisode(1,{route}), item = formattedEpisode(2,{route});
      const name = scenario === "repeated title" ? "Greek" : "Harbour";
      for (const row of [first,item]) {
        const file = row.behaviorHints.filename.replace("Harbour",name);
        row.url = row.url.replace("Harbour",name);
        row.behaviorHints.filename = file;
        const label = row === item && scenario !== "repeated title" ? "FRENCH.AMZN." : "";
        row.description = "📂 " + name + ".S01." + label + "1080p.WEB-DL ┈➤ " + file;
      }
      const other = formattedEpisode(2,{route,team:"Other"});
      const rows = scenario === "foreign first" ? [item,other] : [item];
      const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : rows))]);
      f.meta = async () => ({...series,name});
      globalThis.detailSettings = {preferredAudioOnly:mode === "My audio",audioLang:"en"};
      t.after(() => { globalThis.detailSettings = {}; closeDetail(); });
      await watchEpisode(newHost(),1);
      assert.equal(f.played[0]?.url,first.url);
      const play = f.played[0].options;
      play.onSourceOutcome(first.url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>true});
      if (mode === "drawer") play.browse.play(play.browse.episodes()[1]);
      else if (mode === "Next") play.onNextEpisode();
      else { play.onPrepareNextEpisode(); await flush(); play.onNextEpisode("eof"); }
      await flush();
      const wanted = scenario === "foreign first" ? other : scenario === "foreign alone" && mode === "My audio" ? undefined : item;
      assert.equal(f.played[1]?.url,wanted?.url);
    });
  }
}

for (const route of ["proxy","playback"]) for (const mode of ["Next","drawer","My audio"]) {
  for (const shape of ["Comet","Comet by number","TorBox","no size","season prefix","season suffix"]) {
    test("Detail accepts the proven service reply without preparing its media (" + route + ", " + shape + ", " + mode + ")", async t => {
      const first = formattedEpisode(1,{route});
      const provider = shape.startsWith("Comet") || shape === "TorBox";
      const code = shape === "season prefix" ? "S08-" + routeCode(3,86) :
        shape === "season suffix" ? routeCode(3,86) + "-S08_" : "yH_s3_Njs";
      const item = provider ? suppliedEpisode(shape,2) : formattedEpisode(2,{route,code:route === "proxy" ? "e.auth." + code : code});
      if (shape === "no size") { delete first.behaviorHints.videoSize; delete item.behaviorHints.videoSize; }
      if (shape.startsWith("Comet")) item.url += "?name=Harbour";
      if (shape === "TorBox") item.url = item.url.replace("?token=","/" + item.behaviorHints.filename + "?token=");
      const other = formattedEpisode(2,{route,team:"Other"});
      const play = await fromFormat(t,first,[other,item],mode);
      assert.equal(play?.url,item.url);
    });
  }
}
for (const mode of ["Next","drawer","My audio"]) for (const index of ["null","undefined"]) {
  test("Detail accepts the cached named resolver with a missing single-file index (" + mode + ", " + index + ")", async t => {
    const answer = n => {
      const row = formattedEpisode(n,{route:"direct"});
      row.name = "[TB+] Torrentio 1080p";
      const hash = String(n).repeat(40), file = row.behaviorHints.filename;
      row.behaviorHints.bingeGroup = "torrentio|" + hash;
      row.url = "https://torrentio.invalid/resolve/torbox/config/" + hash + "/" + file + "/" + index + "/" + file;
      return row;
    };
    const first = answer(1), right = answer(2), wrong = {...right,url:right.url.replace("E02","E03")};
    assert.equal((await fromFormat(t,first,[wrong,right],mode))?.url,right.url);
  });
}

for (const mode of ["Next","drawer","My audio"]) for (const route of ["proxy","playback"]) {
  test("Detail uses the same numbered release under new formatter captions (" + mode + ", " + route + ")", async t => {
    const first = formattedEpisode(1,{route}), right = formattedEpisode(2,{route});
    const other = formattedEpisode(2,{route,team:"Other"});
    first.description = "⚙ Updated · S01E01\n" + first.behaviorHints.filename;
    right.description = "🌐 Formatter #22 ▸ S01E02\n" + right.behaviorHints.filename;
    assert.equal((await fromFormat(t,first,[other,right],mode))?.url,right.url);
  });
}

for (const mode of ["Next","drawer","My audio"]) for (const role of ["Inside.the.Episode","Interview"]) {
  test("Detail keeps the full cut ahead of competing clips (" + mode + ", " + role + ")", async t => {
    const first = formattedEpisode(1), full = formattedEpisode(2,{code:"e.real.second"}), extra = formattedEpisode(2);
    first.behaviorHints.videoSize = 14_000_000_000;
    extra.behaviorHints.videoSize = 300_000_000;
    const old = extra.behaviorHints.filename, name = old.replace("1080p",role + ".1080p");
    extra.behaviorHints.filename = name;
    extra.url = extra.url.replace(old,name);
    extra.description = name;
    const other = formattedEpisode(2,{team:"Other"});
    assert.equal((await fromFormat(t,first,[extra,other,full],mode))?.url,full.url);
  });
}

for (const mode of ["Next","drawer","EOF","My audio"]) for (const heading of ["Russian Doll (S01 • E02)","Title: Russian Doll\nSeason: 1\nEpisode: 2"]) {
  test("Detail keeps the watched team when a title resembles audio (" + heading.split("\n")[0] + ", " + mode + ")", async t => {
    const make = (n,team="Group") => reviewFile(reviewName(n).replace("Harbour","Russian.Doll").replace("Group",team));
    const first = make(1), next = make(2), other = make(2,"Other");
    next.description = heading;
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [other,next]))]);
    f.meta = async () => ({...series,name:"Russian Doll"});
    globalThis.detailSettings = {preferredAudioOnly:mode === "My audio",audioLang:"en"};
    t.after(() => {globalThis.detailSettings = {};closeDetail();});
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,next.url);
  });
}

for (const mode of ["Next","drawer","EOF","My audio"]) for (const heading of ["💾 1.4 GB S 31","S01-S03"]) {
  test("Detail keeps the watched team when a separate pack total accompanies the file (" + heading.split("\n")[0] + ", " + mode + ")", async t => {
    const make = (n,team="Group") => reviewFile(reviewName(n).replace("Harbour","Russian.Doll").replace("Group",team));
    const first = make(1), next = make(2), other = make(2,"Other");
    next.description = heading.startsWith("S") ? heading + "\n" + next.behaviorHints.filename : next.behaviorHints.filename + "\n" + heading;
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [other,next]))]);
    f.meta = async () => ({...series,name:"Russian Doll"});
    globalThis.detailSettings = {preferredAudioOnly:mode === "My audio",audioLang:"en"};
    t.after(() => {globalThis.detailSettings = {};closeDetail();});
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,next.url);
  });
}

for (const mode of ["Next","drawer","EOF","My audio"]) for (const heading of ["CAM/","CAM\n"]) {
  test("Detail refuses a low quality source declaration before the episode (" + heading.split("\n")[0] + ", " + mode + ")", async t => {
    const make = (n,team="Group") => reviewFile(reviewName(n).replace("Harbour","Russian.Doll").replace("Group",team));
    const first = make(1), next = make(2), other = make(2,"Other");
    next.description = heading + next.behaviorHints.filename;
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [other,next]))]);
    f.meta = async () => ({...series,name:"Russian Doll"});
    globalThis.detailSettings = {preferredAudioOnly:mode === "My audio",audioLang:"en"};
    t.after(() => {globalThis.detailSettings = {};closeDetail();});
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,other.url);
  });
}

for (const mode of ["Next","drawer","EOF","My audio"]) for (const [label,language] of [["Dutch","nl"],["Hebrew","he"],["VF2","fr"]]) {
  test("Detail uses a verified main language beside the resolution (" + label + ", " + mode + ")", async t => {
    t.after(() => {globalThis.detailSettings = {};closeDetail();});
    for (const tag of [label + ".2160p","2160p." + label]) for (const heard of ["en",language]) {
      const first = reviewFile(reviewName(1)), clean = reviewFile(reviewName(2));
      const marked = reviewFile(reviewName(2).replace("2160p",tag));
      const rows = heard === "en" ? [marked,clean] : [clean,marked];
      const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : rows))]);
      globalThis.detailSettings = {preferredAudioOnly:mode === "My audio",audioLang:heard};
      await watchEpisode(newHost(),1);
      const start = episodeFrame(f,0,heard);
      if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
      else {
        if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
        start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
      }
      await flush();
      assert.equal(f.played[1]?.url,heard === "en" ? clean.url : marked.url,tag + " after " + heard);
      closeDetail();
    }
  });
}

for (const mode of ["Next","drawer","EOF"]) {
  test("a translated title with a two-letter word does not block strict audio in Detail (" + mode + ")", async t => {
    const make = n => reviewFile(reviewName(n).replace("Harbour","La.Casa.de.Papel"));
    const first = make(1), next = make(2);
    next.description = "La Casa De Papel AKA Money Heist S01\n" + next.behaviorHints.filename;
    const f = fixture(id => [addon("a",id.endsWith(":1") ? first : next)]);
    f.meta = async () => ({...series,name:"Money Heist"});
    globalThis.detailSettings = {preferredAudioOnly:true,audioLang:"en"};
    t.after(() => {globalThis.detailSettings = {};closeDetail();});
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,next.url);
  });
}

for (const mode of ["Next","drawer","EOF"]) {
  test("a rotating cached episode with a mixed-audio tag stays eligible in Detail (" + mode + ")", async t => {
    const make = (n,tag) => {
      const file = "Harbour.S01E0" + n + ".2160p.WEB-DL." + tag + "H.264-NTb.mkv";
      const row = reviewFile(file);
      row.name = "[TB⚡] Comet 2160p";
      row.url = "https://worker.example.workers.dev/dl/a" + n + "b/" + file;
      row.description = file;
      row.behaviorHints.bingeGroup = "comet|torbox|" + String(n).repeat(40);
      return row;
    };
    const first = make(1,""), next = make(2,"MULTi.");
    const f = fixture(id => [addon("a",id.endsWith(":1") ? first : next)]);
    globalThis.detailSettings = {preferredAudioOnly:true,audioLang:"en"};
    t.after(() => {globalThis.detailSettings = {};closeDetail();});
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,next.url);
  });
}

for (const mode of ["Next","drawer","EOF"]) for (const index of ["null","undefined","0"]) {
  test("Detail distinguishes a TorBox single file from a selected pack member (" + mode + ", " + index + ")", async t => {
    const member = (n,hash) => {
      const row = releaseMember(n,"",{label:"[TB+] Torrentio 4K",release:"torrentio|" + hash});
      const file = row.behaviorHints.filename;
      row.url = "https://media.invalid/resolve/torbox/fixture/" + hash + "/" + file + "/" + index + "/" + file;
      return row;
    };
    const first = member(1,"1".repeat(40)), same = member(2,"1".repeat(40)), other = member(2,"2".repeat(40));
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [same,other]))]);
    t.after(closeDetail);
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") {
        start.onPrepareNextEpisode();
        await flush();
        assert.equal(await start.onPreloadNextEpisode(),null);
      }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,index === "0" ? same.url : other.url);
    if (index !== "0") assert.equal(f.played[1].options.fallbacks?.includes(same.url) ?? false,false);
  });
}

for (const mode of ["Next","drawer","EOF"]) for (const alternate of [false,true]) {
  for (const tag of ["AMZN","DDP5.1","DV.10bit","HD","iNTERNAL","MAX"]) test("Detail respects a main language before a provider tag in a numbered heading (" + mode + ", " + tag + ", alternate=" + alternate + ")", async t => {
    const first = releaseMember(1), marked = releaseMember(2), other = releaseMember(2,"ENGLISH.",{team:"-Other"});
    marked.description = "Harbour S01E02 FRENCH." + tag + ".2160p ┈➤ " + marked.behaviorHints.filename;
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : alternate ? [marked,other] : [marked]))]);
    globalThis.detailSettings = {preferredAudioOnly:true,audioLang:"en"};
    t.after(() => {globalThis.detailSettings = {};closeDetail();});
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,alternate ? other.url : undefined);
  });
}

for (const title of ["Going.Dutch","Big.Ben","Ben","The.Spanish","Max"]) {
  test("Detail preserves a chapter phrase without spoken audio evidence (" + title + ")", async t => {
    const first = releaseMember(1), named = releaseMember(2), other = releaseMember(2,"ENGLISH.",{team:"-Other"});
    named.url = named.url.replace("2160p",title + ".2160p");
    named.behaviorHints.filename = named.url.split("/").pop();
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [other,named]))]);
    globalThis.detailSettings = {preferredAudioOnly:true,audioLang:"en"};
    t.after(() => {globalThis.detailSettings = {};closeDetail();});
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    start.onPrepareNextEpisode(); await flush();
    start.onNextEpisode("eof"); await flush();
    assert.equal(f.played[1]?.url,named.url);
  });
}

for (const mode of ["Next","drawer","EOF"]) {
  test("Detail keeps a GERMAN.DL member of the watched team (" + mode + ")", async t => {
    const first = releaseMember(1), mixed = releaseMember(2), other = releaseMember(2,"",{team:"-Other"});
    mixed.url = mixed.url.replace("2160p","GERMAN.DL.2160p");
    mixed.behaviorHints.filename = mixed.url.split("/").pop();
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [other,mixed]))]);
    t.after(closeDetail);
    await watchEpisode(newHost(),1);
    const start = episodeFrame(f,0,"en");
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else {
      if (mode === "EOF") { start.onPrepareNextEpisode(); await flush(); }
      start.onNextEpisode(mode === "EOF" ? "eof" : undefined);
    }
    await flush();
    assert.equal(f.played[1]?.url,mixed.url);
  });
}

for (const provider of ["Comet by number","TorBox"]) {
  test("one opaque provider address cannot stand for two files (" + provider + ")", async t => {
    const first = formattedEpisode(1,{route:"playback"}), right = suppliedEpisode(provider,2);
    const other = { ...suppliedEpisode(provider,3),url:right.url };
    assert.equal((await fromFormat(t,first,[right,other]))?.url,undefined);
  });
}

for (const mode of ["Next","drawer","EOF","My audio"]) {
  test("the catalogue premiere vetoes a different edition in Detail (" + mode + ")",async t => {
    const first = formattedEpisode(1), older = formattedEpisode(2), right = formattedEpisode(2,{team:"Other"});
    older.url = older.url.replace("/Harbour.","/Harbour.1999.");
    older.behaviorHints.filename = older.behaviorHints.filename.replace("Harbour.","Harbour.1999.");
    older.description = older.behaviorHints.filename;
    const f = fixture(id => [addon("a",...(id.endsWith(":1") ? [first] : [older,right]))]);
    f.meta = async () => ({...series,releaseInfo:"2022–2026"});
    globalThis.detailSettings = {preferredAudioOnly:mode === "My audio",audioLang:"en"};
    t.after(() => { closeDetail(); globalThis.detailSettings = {}; });
    await watchEpisode(newHost(),1);
    const start = f.played[0].options;
    start.onSourceOutcome(first.url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>true});
    if (mode === "drawer") start.browse.play(start.browse.episodes()[1]);
    else if (mode === "Next") start.onNextEpisode();
    else {
      start.onPrepareNextEpisode(); await flush();
      assert.equal(await start.onPreloadNextEpisode(),null);
      start.onNextEpisode("eof");
    }
    await flush();
    assert.equal(f.played[1]?.url,right.url);
  });
}

for (const shape of ["pack link", "rotating host", "one host"]) for (const mode of ["Next", "EOF", "panel", "same file", "same fingerprint"]) {
  test("a running count follows the watched release (" + shape + ", " + mode + ")", async t => {
    t.after(() => closeDetail());
    const from = episodeAt(7, 1), to = episodeAt(7, 2);
    const hash = "a".repeat(40);
    const file = (n, id = n) => {
      const filename = "[SubsPlease] Harbour - " + n + " (1080p) [ABCD12" + (n % 90) + "].mkv";
      const url = shape === "pack link" ? "https://torrentio.strem.fun/resolve/realdebrid/KEY/" + hash + "/null/" + id + "/" + encodeURIComponent(filename)
        : "https://" + (shape === "one host" ? "a" : n) + "-4.download.real-debrid.com/d/ABCDEFGH" + id + "/" + encodeURIComponent(filename);
      return { name:"[RD+] 1080p", url, behaviorHints:{ filename, bingeGroup: shape === "pack link" ? "torrentio|" + hash : "x|1080p|web", videoSize:1_500_000_000 } };
    };
    const watched = file(143);
    const right = file(144, mode === "same file" ? 143 : 144);
    if (mode === "same fingerprint") watched.behaviorHints.videoHash = right.behaviorHints.videoHash = "0123456789abcdef";
    const f = fixture(id => id === from.id ? [addon("a",watched)] : [addon("a",file(145),right,file(143))]);
    f.meta = async () => ({ ...series, videos:[from,to] });
    await openDetail(newHost(), [],"series",series.id);
    await action("open-episode",{videoId:from.id}); await flush();
    await action("play-best");
    const start = f.played[0].options;
    start.onSourceOutcome(f.played[0].url, { kind: "played", width: 1920, height: 1080 }, { language: "", current: () => true });
    if (mode === "panel") start.browse.play(start.browse.episodes().find(v => v.id === to.id));
    else start.onNextEpisode(mode === "Next" ? undefined : "eof");
    await flush();
    if (mode.startsWith("same ")) {
      assert.equal(f.played.length, 1, "a changed label cannot replay the same file");
      return;
    }
    assert.equal(f.played[1]?.url, right.url);
    assert.equal(f.played[1].options.item.resumeId, to.id);
  });
}
