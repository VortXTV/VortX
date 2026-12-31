import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { setMaxListeners } from "node:events";
import { readFileSync } from "node:fs";
import { Storage, deferred, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Use the real Home rails, viewer storage, installed metadata/stream clients, ranking and Detail.
// Only the transports and final playback sink are synthetic.
registerHooks({ resolve(name, context, next) {
  if (name.endsWith(".css")) return { url: "data:text/javascript,export{}", shortCircuit: true };
  if (context.parentURL?.includes("/main.ts?")) {
    const stub = {
      "./lib/store": `export * from "${new URL("./store.ts", import.meta.url).href + new URL(context.parentURL).search}";
        export const loadInstalledAddons=async()=>globalThis.installed;`,
      "./lib/account": "export const ensureValidSession=async()=>{}, startAccountSync=()=>{}, subscribe=()=>{};",
      "./lib/episodeAlerts": "export const startEpisodeAlerts=()=>{};",
    }[name];
    if (stub) return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  }
  if (context.parentURL?.includes("/views/detail.ts?")) {
    const fixture = {
      "../lib/player": `export const play=async(url,title,options)=>globalThis.plays.push({url,title,options});
        export const currentPlayToken=()=>1, setSkipSegments=()=>{}, close=()=>{}, isPlayerOpen=()=>false;`,
      "../lib/nativePlayer": "export const playNative=async()=>{}, releaseNative=()=>{};",
      "../lib/trailer": 'export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>"en";',
      "../lib/skip": "export const fetchSkipSegments=async()=>[];",
    }[name];
    if (fixture) return { url: "data:text/javascript," + encodeURIComponent(fixture), shortCircuit: true };
  }
  return next(name, context);
} });

const tick = () => new Promise(resolve => setImmediate(resolve));
const movie = { id: "tt71", type: "movie", name: "River" };
const series = { id: "tt72", type: "series", name: "Seaside", videos: [1, 2, 3].map(episode =>
  ({ id: "tt72:1:" + episode, episode, season: 1, title: "Episode " + episode })) };
const media = { name: "1080p WEB-DL", url: "https://media.invalid/film.mp4" };
let realm = 0;
async function setup(t, meta, resumeId = meta.type === "movie" ? meta.id : "tt72:1:2", split = false, native, localRows, restored,
                     transportUrl = "https://fixture.invalid/manifest.json", alternates = [], otherProviders = []) {
  const query = "?auth-fixture=continue" + ++realm;
  globalThis.HTMLElement = class extends EventTarget {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.body.innerHTML = '<main id="main"></main><div id="detail-host"></div>';
  document.documentElement.classList.toggle("tv", split);
  globalThis.location = { hash: "#/", origin: "https://shell.invalid", href: "https://shell.invalid/#/" };
  globalThis.window = Object.assign(new EventTarget(), { matchMedia: () => ({ matches: false }), setTimeout, clearTimeout });
  setMaxListeners(30, window);
  globalThis.sessionStorage = new Storage();
  const local = globalThis.localStorage = restored ?? new Storage();
  local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "owner", name: "Owner" }, { id: "other", name: "Other" }]));
  local.setItem("vortx.web.activeProfile.v1", "owner");
  const addons = [{ transportUrl, manifest: {
    id: "demo", name: "Example", resources: ["meta", "stream"], types: ["movie", "series"] } }];
  otherProviders.forEach((_, index) => addons.unshift({ transportUrl: "https://other" + index + ".invalid/manifest.json",
    manifest: { id: "other" + index, name: "Other", resources: ["stream"], types: ["movie", "series"] } }));
  alternates.forEach((_, index) => addons.push({ transportUrl: "https://meta" + index + ".invalid/manifest.json",
    manifest: { id: "meta" + index, name: "Metadata", resources: ["meta"], types: ["series"] } }));
  local.setItem("vortx.web.addons.v1", JSON.stringify(addons.map(addon => addon.transportUrl)));
  const f = { meta, streams: [media], requests: [], providers: [], visits: [], plays: globalThis.plays = [], local };
  globalThis.fetch = async (url, options) => {
    const { pathname, hostname } = new URL(url);
    f.requests.push(pathname);
    const secondary = /^meta(\d+)\.invalid$/.exec(hostname);
    if (pathname.includes("/meta/")) return Response.json({ meta: await (secondary ? alternates[+secondary[1]] : f.meta) });
    if (pathname.includes("/stream/")) {
      f.providers.push({ hostname, signal: options.signal });
      const other = /^other(\d+)\.invalid$/.exec(hostname);
      if (other) return Response.json({ streams: await Promise.race([otherProviders[+other[1]],
        new Promise((_, reject) => options.signal.addEventListener("abort", () => reject(options.signal.reason), { once: true }))]) });
      f.cache = options?.cache;
      return Response.json({ streams: await f.streams });
    }
    throw Error("Unexpected transport");
  };
  const vault = await import("./vault.ts" + query);
  if (native) seedOwned(session("test"));
  vault.startSessionAuthority();
  const board = await import("../views/board.ts" + query);
  const detail = await import("../views/detail.ts" + query);
  const store = await import("./store.ts" + query);
  const el = id => document.getElementById(id);
  const host = el("detail-host");
  if (native) {
    const { projectNativeSync, nativeAddonIdentity } = await import("./nativeSyncProjection.ts" + query);
    const { setNativeProfiles } = await import("./profiles.ts" + query);
    const { nativeSync } = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).websiteAddonGolden;
    const key = native.key ?? resumeId;
    nativeSync.watches.owner = {
      log: { [key]: { resume_at: 100, resume_ms: native.position, watched_at: 0, times_watched: 0, reset_at: 0, removed_at: 0 } },
      contexts: { [key]: { metaId: meta.id, videoId: resumeId, name: meta.name, type: meta.type,
        durationMs: native.duration ?? 0, updatedAt: 100 } },
    };
    const view = projectNativeSync({ nativeSync });
    view.addonsByProfile.owner = addons.map(addon => ({ addon, identity: nativeAddonIdentity(addon.transportUrl) }));
    view.addonOrderByProfile.owner = view.addonsByProfile.owner.map(({ identity }) => identity);
    setNativeProfiles(view.scope, view.profiles.map(p => ({ ...p, look: {}, restricted: false })));
    store.setNativeAccountProjection(view);
  } else if (localRows) local.setItem("vortx.web.cw.v1", JSON.stringify(localRows));
  else if (!restored) store.recordProgress({ ...meta, resumeId }, 31.25, 120);
  const order = board.renderBoardShell(el("main"), addons);
  await board.loadBoard(addons, order, visit => {
    f.visits.push(visit);
    location.hash = f.card.getAttribute("href");
    void detail.openDetail(host, addons, meta.type, meta.id, undefined, undefined, f.focused, undefined, visit);
  });
  if (split) {
    el("edit-catalogs")?.setAttribute("aria-expanded", "true");
    el("home-cw-split")?.click();
  }
  const card = restored ? [...el("home-viewing").querySelectorAll("a.poster")].find(node =>
    node.getAttribute("href") === "#/detail/" + meta.type + "/" + meta.id) : el("home-viewing").querySelector("a.poster");
  assert.ok(card);
  t.after(() => { board.disposeFeatured(); detail.closeDetail(); });
  return Object.assign(f, { card, host, detail, store, addons, query, click: async init => {
    const event = new FakeEvent("click", { bubbles: true, button: 0, ...init });
    card.querySelector(".poster-name").dispatchEvent(event);
    await tick();
    return event;
  } });
}

const paired = (signature, route = "first") => ({
  name: "720p WEB-DL", url: "https://media.invalid/" + route + "/Seaside.S01E02.720p.mp4?sig=" + signature,
  behaviorHints: { filename: "Seaside.S01E02.720p.mp4", videoSize: 876543210, bingeGroup: "same-pack" },
});
const better = { ...media, url: "https://media.invalid/Seaside.S01E02.1080p.mp4" };

async function rememberPlay(t, meta, row, language) {
  const f = await setup(t, meta);
  f.streams = [row];
  await f.click();
  assert.equal(f.plays.length, 1);
  const { url, options } = f.plays[0];
  options.continuity.measured(1280, 720);
  options.onSourceOutcome(url, { kind: "played", width: 1280, height: 720 },
    language && { language, current: () => true });
  const source = options.continueSource(url);
  assert.match(source, /^[0-9a-f]{64}(?::[0-9a-f]{64}){1,5}(?::h\d{3,4})?$/);
  f.store.recordProgress(options.item, 43, 120, options.continuity.current, source);
  assert.equal(f.store.cwSource(meta.type, meta.id, options.item.resumeId), source);
  return f;
}

test("a full Continue Watching shelf retains each six-part file choice through eviction", async t => {
  const f = await setup(t, movie);
  const item = i => ({ type:"movie", id:"tt" + (90000+i), name:"Film " + i });
  const choice = i => Array.from({length:6},(_,n) => (i*6+n).toString(16).padStart(64,"0")).join(":");
  const save = i => f.store.recordProgress(item(i), 43, 120, () => true, choice(i));
  const read = i => f.store.cwSource("movie",item(i).id,item(i).id);
  for (let i = 1; i <= 40; i++) save(i);
  for (let i = 1; i <= 40; i++) assert.equal(read(i),choice(i));
  save(41);
  assert.equal(read(1),undefined);
  for (let i = 2; i <= 41; i++) assert.equal(read(i),choice(i));
});

for (const meta of [series,movie]) for (const shape of ["proxy","direct","playback"]) {
  for (const copies of [1,2]) {
    test("resume the named release on a rotated address (" + [meta.type, shape, copies] + ")", async t => {
      const copy = (key, team = "Crew", language = "English") => {
        const name = (meta === series ? "Seaside.S01E02" : "River.2024") + ".720p.WEB-DL.x264-" + team + ".mp4";
        const route = shape === "proxy" ? "api/v1/proxy/e.auth." : shape === "playback" ? "api/v1/debrid/playback/config/-/" : "copy/";
        return { name:"[RD+] 720p WEB-DL", description:"Audio: " + language, url:"https://media.invalid/" + route + key + "/" + name,
          behaviorHints:{ filename:name, videoSize:876543210, bingeGroup:"pack-" + team } };
      };
      const before = await rememberPlay(t,meta,copy("mounted"));
      const f = await setup(t,meta,undefined,false,null,null,before.local);
      f.streams = [copy("other","Else","Italian"),copy("fresh")];
      if (copies === 2) f.streams.push(copy("mirror"));
      await f.click();
      assert.equal(f.plays[0]?.url,f.streams[1].url,"the same release wins over another team's first row");
      assert.equal(f.plays[0].options.startSeconds,43);
      const key = f.plays[0].options.continueSource(f.plays[0].url);
      assert.equal(key,before.store.cwSource(meta.type,meta.id,f.plays[0].options.item.resumeId));
      assert.doesNotMatch(JSON.stringify([...f.local.values].filter(([name])=>name.startsWith("vortx.web.continue-source."))),
        /Crew|media\.invalid|auth|fixture\.invalid|Seaside|River|tt72/);
    });
  }
}

for (const meta of [series,movie]) for (const change of [
  "same release", "different team", "other audio", "same file different label", "unlabelled", "different team unknown",
  "repack", "unknown to another team", "expired", "same path wrong episode", "heard English", "no hint same team",
]) {
  test("the saved release only authorises a matching fresh CW choice (" + meta.type + ", " + change + ")", async t => {
    const copy = (token, team = "Crew", audio = "English") => {
      const file = (meta === series ? "Seaside.S01E02" : "River.2024") + ".720p.WEB-DL.x264-" + team + ".mp4";
      return { name:"[RD+] 720p WEB-DL",description:"Audio: " + audio,url:"https://media.invalid/api/v1/proxy/e.auth." + token + "/" + file,
        behaviorHints:{ filename:file, videoSize:876543210, bingeGroup:"service|" + token.repeat(40) } };
    };
    const first = copy("a");
    if (["unknown to another team", "no hint same team", "heard English"].includes(change)) delete first.description;
    const before = await rememberPlay(t,meta,first,change === "heard English" ? "en" : undefined);
    const f = await setup(t,meta,undefined,false,null,null,before.local);
    const next = copy("b",change.startsWith("different team") || change === "heard English" ? "Another" : "Crew",
      ["other audio", "no hint same team"].includes(change) ? "Italian" : "English");
    if (change === "same file different label") next.name = "[TB+] 720p WEB-DL";
    if (change === "unlabelled" || change === "different team unknown") delete next.description;
    if (change === "repack") {
      next.url = next.url.replace(".720p", ".REPACK.720p");
      next.behaviorHints.filename = next.url.split("/").at(-1);
    }
    next.behaviorHints.videoSize++;
    if (change === "expired") next.url += "?expires=10";
    if (change === "same path wrong episode") next.url = next.url.replace("S01E02","S01E04").replace("2024","1999");
    f.streams = [copy("c","Other","Italian")];
    if (change !== "unknown to another team") f.streams.push(next);
    await f.click();
    if (!["expired", "same path wrong episode", "unknown to another team"].includes(change)) {
      assert.equal(f.plays[0]?.url,next.url);
      assert.equal(f.plays[0].options.startSeconds,43);
    } else assert.equal(f.plays.length,0,"let the viewer choose a different release");
  });
}

const refreshFile = (options, floor = 720, signal = new AbortController().signal) =>
  options.directRecovery.next(floor, signal, () => true);

for (const platform of ["browser", "TV", "desktop"]) {
  test(platform + " can renew only the selected episode's direct file once, without losing its next resume", async t => {
    if (platform === "desktop") {
      globalThis.__TAURI__ = { core: { invoke: () => assert.fail("No native command expected") } };
      t.after(() => { delete globalThis.__TAURI__; });
    }
    const before = await rememberPlay(t, series, paired("mounted"));
    const f = await setup(t, series, undefined, platform === "TV", null, null, before.local);
    const initial = paired("current");
    f.streams = [better, initial];
    await f.click();
    assert.equal(f.plays[0].url, initial.url);
    const { options } = f.plays[0];
    assert.equal(options.startSeconds, 43);
    assert.ok(options.directRecovery);
    assert.equal(options.usenetRecovery, undefined);
    const renewed = paired("next", "new");
    options.onSourceOutcome(initial.url, { kind: "failed", code: 2 });
    f.streams = [better, initial, renewed];
    const count = f.requests.length;
    assert.equal(await refreshFile(options), renewed.url);
    assert.equal(f.cache, "reload");
    assert.deepEqual(f.requests.slice(count), [f.requests[count - 1]]);
    assert.equal(options.sourceFacts.get(renewed.url).resolution, 720);
    assert.equal(await refreshFile(options), null);
    assert.equal(f.requests.length, count + 1);
    assert.equal(f.plays.length, 1);
    options.continuity.measured(1280, 720);
    options.onSourceOutcome(renewed.url, { kind: "played", width: 1280, height: 720 });
    const key = options.continueSource(renewed.url);
    assert.match(key, /^[0-9a-f]{64}:[0-9a-f]{64}:h720$/);
    assert.equal(key, before.store.cwSource("series", series.id, "tt72:1:2"));
    f.store.recordProgress(options.item, 54, 120, options.continuity.current, key);
    const again = await setup(t, series, undefined, false, null, null, before.local);
    const next = paired("afterRestart", "latest");
    again.streams = [better, next];
    await again.click();
    assert.equal(again.plays[0].url, next.url);
    assert.equal(again.plays[0].options.startSeconds, 54);
    const memory = [...f.local.values].filter(([name]) => name.startsWith("vortx.web.continue-source."));
    assert.doesNotMatch(JSON.stringify(memory), /media\.invalid|\.mp4|afterRestart|same-pack|tt72/);
  });
}

test("direct renewal accepts a new signature for a named movie file without a release tag", async t => {
  const f = await setup(t, movie);
  f.streams = [{ ...media, url: media.url + "?sig=old" }];
  await f.click();
  f.streams = [{ ...media, url: media.url + "?sig=fresh" }];
  const { options } = f.plays[0];
  assert.equal(await refreshFile(options, 1080), f.streams[0].url);
});

test("episode query coordinates survive a signed route change and a single renewal", async t => {
  const original = paired("old");
  original.url += "&s=1&e=2&expires=9999999999";
  const before = await rememberPlay(t, series, original);
  assert.equal(before.plays[0].options.directRecovery.expired(), false);
  const f = await setup(t, series, undefined, false, null, null, before.local);
  const recent = paired("now", "second");
  recent.url += "&season=01&episode=02&e=9999999999";
  f.streams = [better, recent];
  await f.click();
  assert.equal(f.plays[0]?.url, recent.url);
  assert.equal(f.plays[0].options.startSeconds, 43);
  const fresh = paired("new", "third");
  fresh.url += "&season=1&e=2&exp=9999999999";
  f.streams = [fresh];
  const { options } = f.plays[0];
  assert.equal(options.directRecovery.expired(), false);
  assert.equal(await refreshFile(options), fresh.url);
  assert.equal(await refreshFile(options), null);
});

test("episode query conflicts never authorize an ordinary CW press or a movie", async t => {
  const f = await setup(t, series);
  f.streams = ["season=1&episode=3", "s=2&e=2", "season=1&s=1&episode=2", "s=1&episode=2&Episode=2",
    "season=1", "episode=2", "s=1&e=2&E=2", "e=2", "season=1&e=2&exp=1099999999"]
    .map((query, i) => paired("current" + i + "&" + query));
  await f.click();
  assert.deepEqual(f.plays, []);
  const g = await setup(t, movie);
  g.streams = [{ ...media, url: media.url + "?season=1&episode=2" }];
  await g.click();
  assert.deepEqual(g.plays, []);
});

test("episode query mismatch or repeated coordinates cannot renew a previously confirmed file", async t => {
  const f = await rememberPlay(t, series, paired("old"));
  f.streams = ["s=1&e=2&episode=2", "season=1&episode=3", "s=1&e=2&e=9999999999",
    "season=1&e=2&expires=1099999999"].map((query, i) => paired("new" + i + "&" + query));
  assert.equal(await refreshFile(f.plays[0].options), null);
});

test("direct renewal still recognises a signed file that expired during a pause", async t => {
  const mounted = paired("present");
  mounted.url += "&expires=" + (Date.now() + 60_000);
  const f = await rememberPlay(t, series, mounted);
  const replacement = paired("fresh", "new");
  f.streams = [mounted, replacement];
  const now = Date.now;
  const { directRecovery } = f.plays[0].options;
  assert.equal(directRecovery.expired(), false);
  try {
    Date.now = () => now() + 120_000;
    assert.equal(directRecovery.expired(), true);
    assert.equal(await refreshFile(f.plays[0].options), replacement.url);
  } finally { Date.now = now; }
});

for (const stage of ["original", "new"]) {
  test("direct renewal rejects a conflicting file at the same address in the " + stage + " listing", async t => {
    const before = await rememberPlay(t, series, paired("first"));
    const f = await setup(t, series, undefined, false, null, null, before.local);
    const selected = paired("current"), renewal = paired("new", "other");
    renewal.url += "&token=second";
    const conflict = { name: "1080p", url: renewal.url.replace("sig=new&token=second", "token=second&sig=new") };
    f.streams = stage === "original" ? [conflict, selected] : [selected];
    await f.click();
    assert.equal(f.plays[0].url, selected.url);
    f.streams = stage === "new" ? [conflict, renewal] : [renewal];
    assert.equal(await refreshFile(f.plays[0].options), null);
  });
}

for (const reason of ["episode", "duplicate", "different size", "query", "same address", "lower", "protected", "expired"]) {
  test("direct renewal refuses " + reason + " and does not fall through to a higher ranked row", async t => {
    const f = await rememberPlay(t, series, paired("current"));
    const { options } = f.plays[0];
    const row = paired("fresh", "new");
    f.streams = [better, row];
    if (reason === "episode") row.title = "S01E03";
    if (reason === "duplicate") f.streams.push(paired("duplicate", "third"));
    if (reason === "different size") row.behaviorHints.videoSize++;
    if (reason === "query") row.url += "&file=1";
    if (reason === "same address") row.url = f.plays[0].url;
    if (reason === "protected") row.drm = "widevine";
    if (reason === "expired") row.url += "&expires=1099999999";
    assert.equal(await refreshFile(options, reason === "lower" ? 1080 : 720), null);
    assert.equal(options.sourceFacts.size, 1);
    assert.equal(await refreshFile(options), null);
  });
}

for (const change of ["hidden","offline"]) {
  test("direct renewal does not start a lookup while " + change, async t => {
    const f = await rememberPlay(t, series, paired("current"));
    const count = f.requests.length;
    if (change === "hidden") document.hidden = true;
    else {
      Object.defineProperty(navigator, "connection", { value: { type: "none" }, configurable: true });
      t.after(() => { delete navigator.connection; });
    }
    assert.equal(await refreshFile(f.plays[0].options), null);
    assert.equal(f.requests.length,count);
    assert.equal(f.plays[0].options.sourceFacts.size,1);
  });
}

for (const change of ["viewer", "close", "opt-out", "data saver", "offline", "hidden", "audio", "cancel"]) {
  const retain = ["data saver","hidden","offline"].includes(change);
  test(retain ? "direct renewal retains a pending reply during " + change :
    "direct renewal cannot outlive a change to " + change, async t => {
    const f = await rememberPlay(t, series, paired("current"));
    const { options } = f.plays[0], reply = deferred(), abort = new AbortController();
    const count = f.requests.length;
    f.streams = reply.promise;
    const result = refreshFile(options, 720, abort.signal);
    await tick();
    assert.equal(f.requests.length, count + 1);
    assert.equal(await refreshFile(options), null);
    if (change === "viewer") f.local.setItem("vortx.web.activeProfile.v1", "other");
    if (change === "close") f.detail.closeDetail();
    if (change === "opt-out") {
      const { badSourceAutoRetrySetting } = await import("./badSourceAutoRetry.ts" + f.query);
      assert.equal(badSourceAutoRetrySetting("owner").toggle(), true);
    }
    if (change === "data saver") f.local.setItem("vortx.network-use.v1", "always");
    if (change === "hidden") document.hidden = true;
    if (change === "offline") {
      Object.defineProperty(navigator, "connection", { value: { type: "none" }, configurable: true });
      t.after(() => { delete navigator.connection; });
    }
    if (change === "audio") options.continuity.audioChanged();
    if (change === "cancel") abort.abort();
    const fresh = paired("fresh", "new");
    reply.resolve([fresh]);
    assert.equal(await result, retain ? fresh.url : null);
    assert.equal(options.sourceFacts.size, retain ? 2 : 1);
    assert.equal(f.plays.length, 1, "a retained reply alone never opens a second video");
    assert.equal(f.requests.length, count + 1);
  });
}

test("a proven episode wins after another title, restart, changed listing order and a renewed route", async t => {
  const before = await rememberPlay(t, series, paired("oldSecret"));
  before.store.recordProgress(movie, 25, 100, () => true, "b".repeat(64));
  const device = [...before.local.values].filter(([name]) => name.startsWith("vortx.web.continue-source."));
  assert.equal(device.length, 1);
  assert.doesNotMatch(JSON.stringify(device), /oldSecret|media\.invalid|fixture\.invalid|Seaside|same-pack|tt72/);
  assert.doesNotMatch(before.store.exportBackup(), /continue-source|oldSecret/);
  assert.doesNotMatch(JSON.stringify(before.store.webProgressEntries()), /continue-source|oldSecret|[a-f0-9]{64}/);
  const f = await setup(t, series, undefined, false, null, null, before.local);
  f.streams = [better, paired("freshSecret", "second")];
  await f.click();
  assert.equal(f.cache, "reload");
  assert.equal(f.plays[0].url, f.streams[1].url);
  assert.equal(f.plays[0].options.startSeconds, 43);
  await f.detail.handleDetailClick(f.host.querySelector('[data-action="play-best"]'));
  assert.equal(f.plays.at(-1).url, f.streams[1].url);
});

for (const meta of [series, movie]) {
  test("a remembered " + meta.type + " is in the first batch and starts without waiting for unrelated providers", async t => {
    const old = meta === series ? paired("old") : media;
    const before = await rememberPlay(t, meta, old);
    const pending = deferred();
    const f = await setup(t, meta, undefined, true, null, null, before.local, undefined, [], Array(5).fill(pending.promise));
    const fresh = meta === series ? paired("fresh", "renewed") : { ...media, url: media.url + "?sig=fresh" };
    f.streams = [fresh];
    await f.click();
    assert.ok(f.providers.slice(0, 4).some(row => row.hostname === "fixture.invalid"));
    assert.equal(f.plays.length, 1);
    assert.equal(f.plays[0].url, fresh.url);
    assert.equal(f.plays[0].options.startSeconds, 43);
    assert.ok(f.providers.filter(row => row.hostname !== "fixture.invalid").every(row => row.signal.aborted));
    pending.resolve([better]);
    await tick();
    assert.equal(f.plays.length, 1);
    assert.ok(f.plays[0].options.continuity.current());
  });
}

test("an older file digest can start an exact resume while another provider is still pending", async t => {
  const before = await rememberPlay(t, series, paired("old"));
  const key = before.store.cwSource("series", series.id, "tt72:1:2");
  before.store.recordProgress({ ...series, resumeId: "tt72:1:2" }, 46, 120, () => true, key.split(":")[0]);
  const pending = deferred();
  const f = await setup(t, series, undefined, false, null, null, before.local, undefined, [], [pending.promise]);
  f.streams = [better, paired("renewed")];
  await f.click();
  assert.equal(f.plays[0].url, f.streams[1].url);
  assert.equal(f.plays[0].options.startSeconds, 46);
  pending.resolve([]);
});

for (const change of ["ambiguous", "other file", "expired", "protected", "wrong episode", "withdrawn progress"]) {
  test("early resume waits for normal ranking on " + change, async t => {
    const before = await rememberPlay(t, series, paired("old"));
    const pending = deferred();
    const f = await setup(t, series, undefined, false, null, null, before.local, undefined, [], [pending.promise]);
    const row = paired("fresh");
    if (change === "other file") row.behaviorHints.videoSize++;
    if (change === "expired") row.url += "&expires=1099999999";
    if (change === "protected") row.drm = "widevine";
    if (change === "wrong episode") row.title = "S01E03";
    const first = deferred();
    f.streams = first.promise;
    await f.click();
    if (change === "withdrawn progress") f.store.clearProgress(series.id, series.type);
    first.resolve(change === "ambiguous" ? [row, paired("duplicate")] : [row]);
    await tick();
    assert.deepEqual(f.plays, []);
    pending.resolve([better]);
    await tick();
    if (change === "withdrawn progress") assert.deepEqual(f.plays, []);
    else assert.equal(f.plays[0].url, better.url);
  });
}

test("a duplicate already received from another installation vetoes the early match", async t => {
  const before = await rememberPlay(t, series, paired("old"));
  const pending = deferred(), original = deferred();
  const fresh = paired("new");
  const f = await setup(t, series, undefined, false, null, null, before.local, undefined, [], [[fresh], pending.promise]);
  f.streams = original.promise;
  await f.click();
  assert.deepEqual(f.plays, []);
  original.resolve([fresh]);
  await tick();
  assert.deepEqual(f.plays, []);
  pending.resolve([better]);
  await tick();
  assert.equal(f.plays[0].url, better.url);
});

test("a movie without add-on hints can renew the signature of its exact file", async t => {
  const row = { name: "720p WEB-DL", url: "https://media.invalid/River.mp4?token=first" };
  const before = await rememberPlay(t, movie, row);
  const f = await setup(t, movie, undefined, false, null, null, before.local);
  f.streams = [media, { ...row, url: "https://media.invalid/River.mp4?token=renewed" }];
  await f.click();
  assert.equal(f.plays[0].url, f.streams[1].url);
  f.store.clearProgress(movie.id, movie.type);
  assert.equal(f.store.cwSource(movie.type, movie.id, movie.id), undefined);
  assert.equal([...f.local.values.keys()].some(name => name.startsWith("vortx.web.continue-source.")), false);
});

for (const change of ["ambiguous", "different file", "different add-on", "expired", "another viewer", "finished"]) {
  test("a saved position grants no source preference after " + change, async t => {
    const before = await rememberPlay(t, series, paired("oldSecret"));
    const item = { ...series, resumeId: "tt72:1:2" };
    if (change === "finished") {
      before.store.recordProgress(item, 120, 120);
      assert.equal(before.store.cwSource("series", series.id, item.resumeId), undefined);
      return;
    }
    if (change === "another viewer") {
      before.local.setItem("vortx.web.activeProfile.v1", "other");
      before.local.setItem("vortx.web.cw.v1.other", before.local.getItem("vortx.web.cw.v1"));
      assert.equal(before.store.cwSource("series", series.id, item.resumeId), undefined);
      return;
    }
    // The card must be installed under the new provider. Changing providers after
    // the board captured the tap correctly invalidates the whole launch.
    const f = await setup(t, series, undefined, false, null, null, before.local,
      change === "different add-on" ? "https://replacement.invalid/manifest.json" : undefined);
    const renewed = paired("fresh", "second");
    f.streams = [better, renewed];
    if (change === "ambiguous") f.streams.push(paired("extra", "third"));
    if (change === "different file") renewed.behaviorHints.videoSize++;
    if (change === "expired") renewed.url += "&e=1099999999";
    await f.click();
    assert.equal(f.plays[0].url, better.url);
  });
}

test("an expired copy cannot hide the one fresh link to the played episode", async t => {
  const before = await rememberPlay(t, series, paired("oldSecret"));
  const f = await setup(t, series, undefined, false, null, null, before.local);
  const expired = paired("stale", "old");
  expired.url += "&expires=1099999999";
  const renewed = paired("fresh", "new");
  f.streams = [better, expired, renewed];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, renewed.url);
  assert.equal(f.plays[0].options.startSeconds, 43);
  assert.equal(f.plays[0].options.continueSource(renewed.url), before.store.cwSource("series", series.id, "tt72:1:2"));
});

test("an explicit source choice wins over the saved release", async t => {
  const before = await rememberPlay(t, series, paired("oldSecret"));
  const f = await setup(t, series, undefined, false, null, null, before.local);
  f.streams = [better, paired("fresh", "new")];
  cwControl("options").click();
  cwControl("sources").click();
  f.card = cwCard();
  f.card.dispatchEvent(new FakeEvent("click", { bubbles: true, pointerType: "touch", button: 0 }));
  await tick();
  assert.deepEqual(f.plays, []);
  const row = [...f.host.querySelectorAll('[data-action="play-stream"]')]
    .find(button => button.getAttribute("data-index") === "0");
  assert.ok(row);
  await f.detail.handleDetailClick(row);
  await tick();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, better.url);
  assert.equal(f.plays[0].options.viewerSelectedSource, true);
});

test("one movie press starts the saved place through Watch and keeps a plain shareable Details link", async t => {
  const f = await setup(t, movie);
  assert.deepEqual(f.requests, []);
  assert.equal(f.card.getAttribute("href"), "#/detail/movie/tt71");
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.deepEqual(f.requests, ["/meta/movie/tt71.json", "/stream/movie/tt71.json"]);
  const { url, options } = f.plays[0];
  assert.equal(url, media.url);
  assert.equal(options.startSeconds, 31.25);
  assert.equal(options.continuity.requiredStart, 31.25);
  assert.equal(options.continuity.automatic(), true);
  assert.equal(options.viewerSelectedSource, false);
  await f.detail.openDetail(f.host, f.addons, movie.type, movie.id);
  await tick();
  assert.equal(f.plays.length, 1, "refresh or copying a link cannot replay a press");
});

test("the resumed player keeps the viewer's recommendation controls and resolves focus on the live title", async t => {
  const f = await setup(t, movie);
  await f.click();
  const { browse, returnFocus } = f.plays[0].options;
  assert.ok(browse.recommendations?.read());
  const original = f.host.querySelector('[data-action="play-best"]');
  assert.ok(original);
  assert.equal(returnFocus(), original);
  f.host.innerHTML = '<button data-action="play-best">Resume</button>';
  assert.notEqual(returnFocus(), original);
  assert.equal(returnFocus(), f.host.querySelector("button"));
  location.hash = "#/library";
  assert.equal(returnFocus(), null);
});

test("resuming a movie keeps its optional end screen without waiting for recommendations", async t => {
  const guides = JSON.parse(readFileSync(new URL("./filmOrders.json", import.meta.url)));
  const first = guides[0].films.find(row => row.story === 1);
  const f = await setup(t, { ...movie, id: first.imdb, name: first.title });
  const { postPlaySetting } = await import("./postPlay.ts" + f.query);
  assert.equal(postPlaySetting("owner").enabled, true);
  await f.click();
  assert.equal(f.plays.length, 1);
  const { browse } = f.plays[0].options;
  assert.equal(browse.current(), true);
  assert.ok(browse.postPlay().some(row => row.collection));
});

test("TV OK on a split series rail resolves the saved episode, never a season default", async t => {
  const f = await setup(t, series, undefined, true);
  assert.equal(f.card.closest("section").getAttribute("aria-labelledby"), "rail-cw-series");
  window.tizen = {};
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  const { initTvPlatform } = await import("./tvnav.ts" + f.query);
  initTvPlatform();
  f.card.focus();
  const select = keydown("Enter");
  f.card.dispatchEvent(select);
  assert.equal(select.defaultPrevented, true);
  f.card.dispatchEvent(keydown("Enter", { repeat: true }));
  await tick();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.item.resumeId, "tt72:1:2");
  assert.equal(f.plays[0].options.continuity.requiredStart, 31.25);
  assert.equal(f.plays[0].options.continuity.automatic(), true);
  assert.deepEqual(f.requests, ["/meta/series/tt72.json", "/stream/series/tt72:1:2.json"]);
});

test("TV rail refresh keeps focus on Details so OK cannot unexpectedly resume", async t => {
  const f = await setup(t, series, undefined, true);
  const details = f.card.closest(".card-wrap").querySelector(".card-details");
  details.focus();
  window.dispatchEvent(new Event("vortx:progress-removed"));
  assert.notEqual(document.activeElement, details);
  assert.equal(document.activeElement.classList.contains("card-details"), true);
  document.activeElement.click();
  assert.deepEqual(f.visits, []);
});

test("Details, modifiers, context menus and removal never consume a resume action", async t => {
  const f = await setup(t, movie);
  const details = f.card.closest(".card-wrap").querySelector(".card-details");
  assert.equal(details?.getAttribute("href"), f.card.getAttribute("href"));
  assert.match(f.card.getAttribute("aria-label"), /Resume.*River/);
  details.click();
  f.card.closest(".card-wrap").querySelector(".card-remove").click();
  await f.click({ ctrlKey: true });
  await f.click({ button: 1 });
  f.card.dispatchEvent(new FakeEvent("contextmenu", { bubbles: true }));
  assert.deepEqual(f.visits, []);
  assert.deepEqual(f.requests, []);
});

for (const mode of ["first", "second", "exhausted", "empty", "denied", "cancel", "profile", "route", "progress"]) {
  test("Home retries only a temporary missed listing for the same press (" + mode + ")", async t => {
    const f = await setup(t, series);
    const read = globalThis.fetch;
    let requests = 0;
    globalThis.fetch = (url, options) => {
      if (!new URL(url).pathname.includes("/stream/")) return read(url, options);
      requests++;
      if (mode === "empty") return Response.json({ streams: [] });
      if (mode === "denied") return Promise.resolve(new Response(null, { status: 403 }));
      if (mode === "first" && requests === 2 || mode === "second" && requests === 3) {
        return read(url, options);
      }
      return Promise.resolve(new Response(null, { status: 503 }));
    };
    t.after(() => { globalThis.fetch = read; });
    t.mock.timers.enable({ apis: ["setTimeout"] });
    await f.click();
    assert.equal(requests, 1);
    assert.equal(f.plays.length, 0);
    if (mode === "cancel") f.host.querySelector("[data-cancel-resume]").click();
    if (mode === "profile") f.local.setItem("vortx.web.activeProfile.v1", "other");
    if (mode === "route") location.hash = "#/library";
    if (mode === "progress") f.store.recordProgress({ ...series, resumeId: "tt72:1:1" }, 50, 120);
    for (const wait of [1500, 5000, 10000]) {
      t.mock.timers.tick(wait);
      await tick();
    }
    assert.equal(requests, mode === "first" ? 2 : ["second", "exhausted"].includes(mode) ? 3 : 1);
    assert.equal(f.plays.length, ["first", "second"].includes(mode) ? 1 : 0);
    if (f.plays.length) assert.equal(f.plays[0].options.startSeconds, 31.25);
    if (mode === "exhausted") assert.equal(f.host.querySelector("[data-cancel-resume]"), null);
  });
}

test("while the resolver is pending the viewer can cancel without exposing a second Play button", async t => {
  const f = await setup(t, series);
  const pending = deferred();
  f.streams = pending.promise;
  await f.click();
  assert.equal(f.requests.length, 2);
  assert.equal(f.host.querySelector('[data-action="play-best"]'), null);
  const cancel = f.host.querySelector('[data-cancel-resume]');
  assert.ok(cancel);
  cancel.click();
  pending.resolve([media]);
  await tick();
  assert.deepEqual(f.plays, []);
});

for (const change of ["progress", "profile", "route", "hidden", "removed source"]) {
  test("a delayed listing cannot start after changed " + change, async t => {
    const f = await setup(t, series);
    const pending = deferred();
    f.streams = pending.promise;
    await f.click();
    assert.equal(f.requests.length, 2);
    if (change === "progress") f.store.recordProgress({ ...series, resumeId: "tt72:1:1" }, 50, 120);
    if (change === "profile") f.local.setItem("vortx.web.activeProfile.v1", "other");
    if (change === "route") location.hash = "#/library";
    if (change === "hidden") document.hidden = true;
    if (change === "removed source") f.local.removeItem("vortx.web.addons.v1");
    pending.resolve([media]);
    await tick();
    assert.deepEqual(f.plays, []);
    if (change === "profile" || change === "removed source") {
      assert.equal(f.host.querySelector("[data-cancel-resume]"), null, "no dead pending control on a revoked listing");
    }
  });
}

test("a repainted position cannot retarget a stale poster", async t => {
  const f = await setup(t, series);
  f.store.recordProgress({ ...series, resumeId: "tt72:1:3" }, 10, 120);
  await f.click();
  assert.deepEqual(f.visits, []);
});

for (const [name, bad] of [
  ["missing", series.videos.filter(v => v.episode !== 2)],
  ["duplicate", [...series.videos, series.videos[1]]],
  ["scheduled", series.videos.map(v => ({ ...v, live: true }))],
  ["unaired", series.videos.map(v => ({ ...v, released: "2999-01-01" }))],
]) test(name + " episode stays on title choices without requesting another episode", async t => {
  const f = await setup(t, { ...series, videos: bad });
  await f.click();
  assert.deepEqual(f.requests, ["/meta/series/tt72.json"]);
  assert.deepEqual(f.plays, []);
  assert.match(f.host.textContent, /Seaside/);
});

test("a protected, wrong-episode, not-ready or archive listing falls back to the exact episode", async t => {
  const f = await setup(t, series);
  f.streams = [{ ...media, drm: true }, { ...media, name: "S01E03 1080p" },
    { ...media, behaviorHints: { notWebReady: true } }, { ...media, rarUrls: [] }, { ...media, nzbUrl: "https://example.invalid/a" }];
  await f.click();
  assert.equal(f.requests.at(-1), "/stream/series/tt72:1:2.json");
  assert.deepEqual(f.plays, []);
  assert.ok(f.host.querySelector('[data-action="close-episode"]'));
});

for (const [position, duration] of [[0, 0], [99000, 100000], [42500, 0]]) {
  test("accepted native offset " + position + " targets the same verified episode", async t => {
    const f = await setup(t, series, "tt72:1:2", true, { position, duration });
    await f.click();
    assert.equal(f.plays.length, 1);
    assert.equal(f.plays[0].options.item.resumeId, "tt72:1:2");
    assert.equal(f.plays[0].options.startSeconds, position / 1000);
    assert.equal(f.plays[0].options.continuity.requiredStart, position ? position / 1000 : undefined);
  });
}

const emptySeries = { ...series, videos: [], releaseInfo: "2024" };
const upNext = { position: 0, duration: 0 };
const fallbackSeries = (t, alternate, first = emptySeries) =>
  setup(t, first, "tt72:1:2", true, upNext, undefined, undefined, undefined, [alternate, series]);

test("Up Next confirms the exact episode with one more metadata add-on after an empty series reply", async t => {
  const f = await fallbackSeries(t, { ...series, description: "Do not replace original title details" });
  f.streams = [paired("now")];
  await f.click();
  assert.deepEqual(f.requests, ["/meta/series/tt72.json", "/meta/series/tt72.json", "/stream/series/tt72:1:2.json"]);
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.item.resumeId, "tt72:1:2");
  assert.equal(f.plays[0].options.startSeconds, 0);
  assert.doesNotMatch(f.host.textContent, /Do not replace/);
});

test("a second inventory can confirm a browser resume without losing the remembered release", async t => {
  const before = await rememberPlay(t, series, paired("old"));
  const f = await setup(t, emptySeries, undefined, false, null, null, before.local, undefined, [series]);
  f.streams = [better, paired("fresh")];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, f.streams[1].url);
  assert.equal(f.plays[0].options.startSeconds, 43);
});

for (const [reason, peer] of [
  ["another title", { ...series, id: "tt73" }],
  ["another year", { ...series, releaseInfo: "2023" }],
  ["a hidden listing", { ...series, hidden: true }],
  ["an inventory containing a withheld neighbour", { ...series, videos: [{ ...series.videos[0], hidden: true }, series.videos[1]] }],
  ["a partial listing", { ...series, partial: true }],
  ["a missing episode", { ...series, videos: [series.videos[0]] }],
  ["a duplicate", { ...series, videos: [...series.videos, series.videos[1]] }],
  ...[ { released: "2999-01-01" }, { live: true }, { parentId: "tt99" }, { hidden: true }, { episode: 99 } ]
    .map(change => [Object.keys(change)[0], { ...series, videos: [{ ...series.videos[1], ...change }] }]),
]) test("Up Next refuses " + reason + " in a second listing without trying a third", async t => {
  const f = await fallbackSeries(t, peer);
  await f.click();
  assert.deepEqual(f.requests, ["/meta/series/tt72.json", "/meta/series/tt72.json"]);
  assert.deepEqual(f.plays, []);
});

for (const [reason, meta] of [
  ["a hidden title", { ...emptySeries, private: true }],
  ["a partial title", { ...emptySeries, hasMore: true }],
  ["an unaired episode", { ...series, videos: [{ ...series.videos[1], released: "2999-01-01" }] }],
  ["a conflict", { ...series, videos: [...series.videos, series.videos[1]] }],
]) test("Up Next cannot use a second listing to bypass " + reason, async t => {
  const f = await fallbackSeries(t, series, meta);
  await f.click();
  assert.deepEqual(f.requests, ["/meta/series/tt72.json"]);
  assert.deepEqual(f.plays, []);
});

for (const change of ["Cancel", "profile", "native sign-out", "add-on", "visibility"]) {
  test("Up Next discards a pending second inventory after " + change, async t => {
    const reply = deferred();
    const f = change === "profile" ?
      await setup(t, emptySeries, undefined, true, null, null, null, undefined, [reply.promise]) :
      await fallbackSeries(t, reply.promise);
    await f.click();
    assert.equal(f.requests.length, 2);
    if (change === "Cancel") f.host.querySelector("[data-cancel-resume]").click();
    if (change === "profile") f.local.setItem("vortx.web.activeProfile.v1", "other");
    if (change === "native sign-out") f.store.setNativeAccountProjection(null);
    if (change === "add-on") f.addons[1].transportUrl = "https://changed.invalid/manifest.json";
    if (change === "visibility") document.hidden = true;
    reply.resolve(series);
    await tick();
    assert.equal(f.requests.length, 2);
    assert.deepEqual(f.plays, []);
  });
}

for (const action of ["details", "sources"]) {
  test("Continue Watching set to " + action + " never launches the automatic episode check", async t => {
    const f = await setup(t, emptySeries, undefined, false, null, null, null, undefined, [series]);
    cwControl("options").click();
    cwControl(action).click();
    f.card = cwCard();
    f.card.dispatchEvent(new FakeEvent("click", { bubbles: true, pointerType: "touch", button: 0 }));
    await tick();
    assert.ok(f.requests.length <= 1);
    assert.deepEqual(f.plays, []);
  });
}

test("a conflicting native watch context cannot attach the first episode's time to the second", async t => {
  const f = await setup(t, series, "tt72:1:2", true, { key: "tt72:1:1", position: 42120, duration: 600000 });
  await f.click();
  assert.deepEqual(f.requests, []);
  assert.equal(f.plays.length, 0);
});

const episodeWith = (episode, flags) => ({ ...series,
  videos: series.videos.map(row => row.episode === episode ? { ...row, ...flags } : row) });

for (const [name, target] of [
  ["a private movie", { ...movie, private: true }],
  ["a blocked movie video", { ...movie, videos: [{ id: movie.id, blocked: true }] }],
  ["a movie denying playback", { ...movie, behaviorHints: { allowPlayback: false } }],
  ["a withheld series", { ...series, hidden: true }],
  ["a hidden episode", episodeWith(2, { hidden: true })],
  ["a region-blocked episode", episodeWith(2, { behaviorHints: { regionBlocked: true } })],
  ["an episode denying playback", episodeWith(2, { rights: { allowPlayback: false } })],
]) test("primary metadata veto stops a remembered release before lookup for " + name, async t => {
  const film = target.type === "movie";
  const initial = await rememberPlay(t, film ? movie : series, film ? media : paired("old"));
  const f = await setup(t, target, undefined, true, null, null, initial.local, undefined, [series]);
  f.streams = [film ? media : paired("renewed")];
  await f.click();
  assert.deepEqual(f.requests, ["/meta/" + target.type + "/" + target.id + ".json"]);
  assert.deepEqual(f.plays, []);
  assert.equal(f.host.querySelector("[data-cancel-resume]"), null);
});

for (const hidden of [false, true]) {
  test("an ordinary title visit requests a saved-file refresh only while allowed, hidden=" + hidden, async t => {
    const initial = await rememberPlay(t, movie, media);
    const f = await setup(t, { ...movie, hidden }, undefined, false, null, null, initial.local);
    location.hash = "#/detail/movie/" + movie.id;
    await f.detail.openDetail(f.host, f.addons, movie.type, movie.id);
    await tick();
    assert.equal(f.cache === "reload", !hidden);
    assert.deepEqual(f.plays, []);
  });
}

test("primary metadata veto checks a focused movie before starting a speculative lookup", async t => {
  const f = await setup(t, movie);
  const pending = deferred(), abort = new AbortController();
  const { addonOrder } = await import("./addonOrder.ts" + f.query);
  f.focused = { id: movie.id, installed: f.addons, provider: f.addons[0], title: pending.promise,
    signal: abort.signal, order: addonOrder(f.addons, "stream"), current: () => true, cancel: () => abort.abort() };
  await f.click();
  assert.deepEqual(f.requests, []);
  pending.resolve({ ...movie, private: true });
  await tick();
  assert.deepEqual(f.requests, []);
  assert.deepEqual(f.plays, []);
});

for (const hidden of [1, 2, 3]) {
  test("primary metadata veto when advancing a finished episode with E" + hidden + " withheld", async t => {
    const f = await setup(t, episodeWith(hidden, { hidden: true }), "tt72:1:2", true, null,
      [{ ...series, resumeId: "tt72:1:2", position: 119, duration: 120, updatedAt: 100 }]);
    await f.click();
    assert.deepEqual(f.requests, hidden === 1 ? ["/meta/series/tt72.json", "/stream/series/tt72:1:3.json"] : ["/meta/series/tt72.json"]);
    assert.deepEqual(f.plays.map(play => play.options.item.resumeId), hidden === 1 ? ["tt72:1:3"] : []);
  });
}

test("primary metadata veto on another episode preserves the saved file and its offset", async t => {
  const before = await rememberPlay(t, series, paired("old"));
  const f = await setup(t, episodeWith(1, { blocked: true }), undefined, false, null, null, before.local);
  f.streams = [better, paired("renewed")];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, f.streams[1].url);
  assert.equal(f.plays[0].options.startSeconds, 43);
});

test("a legacy finished episode advances only to an adjacent aired episode", async t => {
  const f = await setup(t, series, "tt72:1:2", true, null,
    [{ ...series, resumeId: "tt72:1:2", position: 119, duration: 120, updatedAt: 100 }]);
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.item.resumeId, "tt72:1:3");
  assert.equal(f.plays[0].options.startSeconds, 0);
});

test("a completed finale never loops to its own first episode", async t => {
  const f = await setup(t, series, "tt72:1:3", true, null,
    [{ ...series, resumeId: "tt72:1:3", position: 119, duration: 120, updatedAt: 100 }]);
  await f.click();
  assert.deepEqual(f.requests, ["/meta/series/tt72.json"]);
  assert.equal(f.plays.length, 0);
});

test("desktop uses the same one-press direct link and never falls through to a raw torrent", async t => {
  globalThis.__TAURI__ = { core: { invoke: () => assert.fail("No native command expected") } };
  t.after(() => { delete globalThis.__TAURI__; });
  const f = await setup(t, movie);
  f.streams = [{ name: "2160p", infoHash: "1".repeat(40), fileIdx: 0 }, media];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, media.url);
  assert.equal(f.plays[0].options.startSeconds, 31.25);
});

for (const [reason, patch] of [
  ["expired", { url: "https://media.invalid/movie.mp4?expires=1" }],
  ["elapsed e deadline", { url: "https://media.invalid/movie.mp4?e=1099999999" }],
  ["wrong season", { name: "Season 2 Episode 2 2160p" }],
  ["wrong season folder", { url: "https://media.invalid/Season%202/Episode%202.mp4" }],
  ["another episode in filename", { url: "https://media.invalid/stream?filename=Seaside.S01E03.mp4" }],
  ["another episode in a second filename", { url: "https://media.invalid/stream?file=S01E02.mp4&File=S01E03.mp4" }],
  ["another season in a path", { url: "https://media.invalid/stream?path=Season+2%2FEpisode+2.mp4" }],
  ["an archive name", { url: "https://media.invalid/stream?name=Seaside.7Z" }],
  ["a preview filename", { url: "https://media.invalid/stream?file=Sample%2Emp4" }],
  ["trailer", { url: "https://media.invalid/TRAILER.mp4" }],
  ["another episode range", { name: "1080p S01E02-E03" }],
  ["archive", { archive: {} }],
  ["torrent descriptor", { url: "https://media.invalid/movie.torrent" }],
]) test("reject a source with " + reason + " evidence even if it ranks first", async t => {
  const f = await setup(t, series);
  f.streams = [{ ...media, name: "2160p", ...patch }, { ...media, url: "https://media.invalid/s01e02.mp4" }];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, "https://media.invalid/s01e02.mp4");
});

test("file evidence stays separate from opaque provider metadata", async t => {
  const f = await setup(t, series);
  f.streams = [{ ...media, url: "https://media.invalid/stream?file=S01E02.mp4&opaque=S02E17.7z" }];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].url, f.streams[0].url);
});

test("a contradictory custom episode parent cannot be a direct resume", async t => {
  const episode = { id: "custom:123:1:2", season: 1, episode: 2 };
  const f = await setup(t, { ...series, id: "custom:555", videos: [episode] }, episode.id);
  await f.click();
  assert.equal(f.plays.length, 0);
});

test("a movie response containing an episodic inventory needs a choice", async t => {
  const f = await setup(t, { ...movie, videos: series.videos });
  await f.click();
  assert.equal(f.plays.length, 0);
});

test("resuming a verified opaque episode carries the clicked title's own position", async t => {
  const episode = { id: "cut-b", season: 1, episode: 2 };
  const meta = { ...series, videos: [episode] };
  const f = await setup(t, meta, episode.id);
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.item.resumeId, episode.id);
  assert.equal(f.plays[0].options.startSeconds, 31.25);
});

test("same route reopened while a search is pending gets no earlier press", async t => {
  const f = await setup(t, series);
  const pending = deferred();
  f.streams = pending.promise;
  await f.click();
  f.streams = [media];
  await f.detail.openDetail(f.host, f.addons, series.type, series.id);
  pending.resolve([media]);
  await tick();
  assert.equal(f.plays.length, 0);
});

test("a fresh matching release cannot automatically fall back to an expired mirror", async t => {
  const f = await setup(t, series);
  const row = { name: "[RD+] 1080p WEB-DL", description: "English", infoHash: "a".repeat(40), fileIdx: 1,
    behaviorHints: { bingeGroup: "edition" } };
  const url = "https://media.invalid/s01e02.mp4";
  f.streams = [{ ...row, url }, { ...row, url: url + "?expires=1" }, { ...row, url: url + "?mirror=2" }];
  await f.click();
  assert.equal(f.plays.length, 1);
  assert.deepEqual(f.plays[0].options.fallbacks, [url, url + "?mirror=2"]);
});

test("the viewer's automatic quality protection still applies to a Home press", async t => {
  const f = await setup(t, movie);
  const { sourcePreferenceEditor } = await import("./sourcePreferences.ts" + f.query);
  sourcePreferenceEditor().toggle("guardAutoQuality");
  f.streams = [{ ...media, name: "480p" }];
  await f.click();
  assert.equal(f.plays.length, 0);
  assert.ok(f.host.querySelector('[data-action="toggle-sources"]'));
});

test("Continue Watching still plays directly on mobile while VortX Save data is on", async t => {
  const f = await setup(t, movie);
  localStorage.setItem("vortx.network-use.v1", "always");
  Object.defineProperty(navigator, "connection", { value: { type: "cellular", metered: true, saveData: true }, configurable: true });
  t.after(() => { delete navigator.connection; localStorage.removeItem("vortx.network-use.v1"); });
  await f.click();
  assert.equal(f.plays.length, 1);
});

test("no automatic playback while the browser reports offline", async t => {
  const f = await setup(t, movie);
  Object.defineProperty(navigator, "connection", { value: { type: "none" }, configurable: true });
  t.after(() => { delete navigator.connection; });
  await f.click();
  assert.equal(f.plays.length, 0);
  assert.ok(f.host.querySelector('[data-action="play-best"]'));
});

test("a Cancel during metadata cannot send an episode request or accept a late reply", async t => {
  const f = await setup(t, series);
  const pending = deferred();
  f.meta = pending.promise;
  await f.click();
  f.host.querySelector("[data-cancel-resume]").click();
  pending.resolve(series);
  await tick();
  assert.equal(location.hash, "#/");
  assert.deepEqual(f.requests, ["/meta/series/tt72.json"]);
  assert.deepEqual(f.plays, []);
});

test("the shared shell handles TV select once, leaves Back available and never serializes playback authority", async t => {
  const f = await setup(t, series);
  globalThis.installed = f.addons;
  f.detail.closeDetail();
  document.body.innerHTML = '<div id="app"></div>';
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  document.hasFocus = () => true;
  Object.assign(document.documentElement.style, { setProperty() {}, removeProperty() {} });
  window.webOS = {};
  window.setInterval = () => 1;
  window.clearInterval = () => {};
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  location.pathname = "/";
  location.search = "?tv=1";
  const pushed = [];
  globalThis.history = { pushState(state, _, hash) { pushed.push({ state, hash }); location.hash = hash; } };
  await import("../main.ts" + f.query);
  await tick();
  const card = document.getElementById("home-viewing").querySelector("a.poster");
  card.focus();
  card.dispatchEvent(keydown("Enter"));
  assert.equal(pushed.length, 0, "a pending long press must not start the movie");
  card.dispatchEvent(keydown("Enter", { repeat: true }));
  card.dispatchEvent(new FakeEvent("keyup", { key: "Enter", bubbles: true }));
  await tick();
  assert.deepEqual(pushed, [{ state: null, hash: "#/detail/series/tt72" }]);
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].options.startSeconds, 31.25);
  window.dispatchEvent(new Event("hashchange"));
  await tick();
  assert.equal(f.plays.length, 1);
  location.hash = "#/";
  window.dispatchEvent(new Event("hashchange"));
  await tick();
  const second = document.getElementById("home-viewing").querySelector("a.poster");
  const pending = deferred();
  f.streams = pending.promise;
  second.focus();
  second.dispatchEvent(keydown("Enter"));
  second.dispatchEvent(new FakeEvent("keyup", { key: "Enter", bubbles: true }));
  await tick();
  assert.ok(document.activeElement.hasAttribute("data-cancel-resume"));
  document.activeElement.dispatchEvent(keydown("GoBack", { keyCode: 461 }));
  assert.equal(location.hash, "#/");
  window.dispatchEvent(new Event("hashchange"));
  pending.resolve([media]);
  await tick();
  assert.equal(f.plays.length, 1, "Back cancelled the pending press");
});

for (const change of ["position", "provider", "route", "profile"]) {
  test("a changed " + change + " before the initial seek retires the press", async t => {
    const f = await setup(t, series);
    await f.click();
    const guard = f.plays[0].options.continuity;
    assert.ok(guard.current() && guard.automatic());
    if (change === "position") f.store.recordProgress({ ...series, resumeId: "tt72:1:2" }, 42, 120);
    if (change === "provider") f.local.removeItem("vortx.web.addons.v1");
    if (change === "route") location.hash = "#/library";
    if (change === "profile") f.local.setItem("vortx.web.activeProfile.v1", "other");
    assert.equal(guard.current() && guard.automatic(), false);
  });
}

test("the first confirmed picture releases the progress check so the player's own updates remain valid", async t => {
  const f = await setup(t, series);
  await f.click();
  const guard = f.plays[0].options.continuity;
  guard.measured(1920, 1080);
  f.store.recordProgress({ ...series, resumeId: "tt72:1:2" }, 42, 120);
  assert.ok(guard.current() && guard.automatic());
});

const cwControl = name => document.getElementById("cw-" + name);
const cwCard = () => document.getElementById("home-viewing").querySelector("a.poster");

for (const mode of ["sources", "play"]) {
  for (const advanced of [false, true]) test("Home " + mode + " hides the " +
      (advanced ? "adjacent" : "partly viewed") + " episode preview until requested", async t => {
    const index = advanced ? 2 : 1;
    const meta = { ...series, videos: series.videos.map((video, i) => i !== index ? video : {
      ...video, title: "Hidden finale", overview: "Hidden plot", thumbnail: "https://art.invalid/hidden.jpg",
    }) };
    const f = await setup(t, meta, "tt72:1:2", false, null,
      [{ ...series, resumeId: "tt72:1:2", position: advanced ? 119 : 19, duration: 120, updatedAt: 100 }]);
    cwControl("options").click();
    cwControl(mode).click();
    cwCard().click();
    await tick();
    assert.equal(f.requests.at(-1), "/stream/series/tt72:1:" + (index + 1) + ".json");
    assert.equal(f.plays.length, mode === "sources" ? 0 : 1);
    assert.doesNotMatch(f.host.innerHTML, /Hidden finale|Hidden plot|hidden\.jpg/);
  });
}

test("Continue Watching buttons edit only this viewer's Home settings and preserve names, progress and keyboard focus", async t => {
  const f = await setup(t, { ...movie, poster: "https://art.invalid/poster.jpg" });
  const prior = new Map(f.local.values);
  assert.ok(cwControl("options"));
  cwControl("options").click();
  assert.equal(cwControl("play").getAttribute("aria-pressed"), "true");
  assert.ok(cwCard().querySelector("img"));
  assert.match(cwCard().textContent, /2 min left/);
  for (const field of ["art", "badges", "labels", "details"]) {
    const button = cwControl(field);
    button.focus();
    button.click();
    assert.equal(document.activeElement, cwControl(field));
  }
  assert.equal(cwCard().querySelector("img"), null);
  assert.equal(cwCard().querySelector(".cw-badge"), null);
  assert.equal(cwCard().querySelector(".poster-name"), null);
  assert.match(cwCard().getAttribute("aria-label"), /Details.*River.*2 min left/);
  assert.equal(cwCard().querySelector(".cw-progress span").getAttribute("style"), "width:26%");
  assert.equal(cwCard().getAttribute("href"), "#/detail/movie/tt71");
  assert.equal(cwCard().dispatchEvent(new FakeEvent("click", { bubbles: true, pointerType: "touch" })), true);
  assert.deepEqual(f.visits, []);
  assert.deepEqual(f.requests, []);
  for (const [key, value] of prior) assert.equal(f.local.values.get(key), value);
  const changes = [...f.local.values].filter(([key]) => !prior.has(key));
  assert.equal(changes.length, 1);
  assert.match(changes[0][0], /^vortx\.web\.home\.v1\./);
  assert.doesNotMatch(changes[0][1], /https|River|tt71/);
  const board = await import("../views/board.ts" + f.query);
  const reload = () => board.loadBoard(f.addons, board.renderBoardShell(document.getElementById("main"), f.addons));
  await reload();
  assert.equal(cwControl("details").getAttribute("aria-pressed"), "true");
  f.local.setItem("vortx.web.activeProfile.v1", "other");
  f.store.recordProgress(movie, 35, 100);
  await reload();
  assert.equal(cwControl("play").getAttribute("aria-pressed"), "true");
  assert.ok(cwCard().querySelector(".poster-name"));
});

test("direct Finish within choices keep Unknown separate, recover an empty rail and never start a lookup", async t => {
  const at = Date.now();
  const rows = [movie, { ...movie, id: "tt74", name: "Long" }, { ...movie, id: "tt75", name: "Uncertain" }]
    .map((item, i) => ({ ...item, resumeId: item.id, position: 30, duration: [1830, 1830.001, 0][i], updatedAt: at - i }));
  const f = await setup(t, movie, movie.id, false, null, rows);
  const names = id => document.getElementById(id)?.closest(".rail-section").querySelectorAll("a.poster")
    .map(node => node.getAttribute("title"));
  assert.ok(cwControl("30"));
  cwControl("30").click();
  assert.deepEqual(names("rail-cw"), ["River"]);
  assert.deepEqual(names("rail-cw-unknown"), ["Uncertain"]);
  cwControl("60").click();
  assert.deepEqual(names("rail-cw"), ["River", "Long"]);
  cwControl("idle").click();
  assert.equal(cwCard(), null);
  assert.match(document.getElementById("home-viewing").textContent, /No matches/);
  cwControl("all").click();
  assert.deepEqual(names("rail-cw"), ["River", "Long", "Uncertain"]);
  assert.deepEqual(f.requests, []);
  assert.equal(f.local.getItem("vortx.web.cw.v1"), JSON.stringify(rows));
});

for (const tv of [false, true]) test((tv ? "TV OK" : "Touch") + " can choose an exact episode source without starting playback", async t => {
  const f = await setup(t, series, undefined, tv);
  assert.ok(cwControl("options"));
  cwControl("options").click();
  cwControl("sources").click();
  f.card = cwCard();
  assert.match(f.card.getAttribute("aria-label"), /Choose a source.*Seaside/);
  assert.deepEqual(f.requests, []);
  if (tv) {
    window.tizen = {};
    globalThis.MutationObserver = class { observe() {} };
    globalThis.requestAnimationFrame = () => 0;
    const { initTvPlatform } = await import("./tvnav.ts" + f.query);
    initTvPlatform();
    f.card.focus();
    f.card.dispatchEvent(keydown("Enter"));
    f.card.dispatchEvent(keydown("Enter", { repeat: true }));
  } else f.card.dispatchEvent(new FakeEvent("click", { bubbles: true, pointerType: "touch", button: 0 }));
  await tick();
  assert.equal(f.visits.length, 1);
  assert.deepEqual(f.requests, ["/meta/series/tt72.json", "/stream/series/tt72:1:2.json"]);
  assert.deepEqual(f.plays, []);
  const button = f.host.querySelector('[data-action="play-stream"]');
  assert.ok(button);
  assert.equal(document.activeElement, button);
  await f.detail.handleDetailClick(button);
  await tick();
  assert.equal(f.plays.length, 1);
  const { options } = f.plays[0];
  assert.equal(options.viewerSelectedSource, true);
  assert.equal(options.item.resumeId, "tt72:1:2");
  assert.equal(options.startSeconds, undefined, "manual source selection uses the player's live saved position");
  assert.equal(f.store.cwPosition(options.item.resumeId), 31.25);
});

test("a same-profile settings change arriving before storage notification cannot turn a stale tap into Play", async t => {
  const f = await setup(t, movie);
  const { openHomeChoices } = await import("./homeChoices.ts" + f.query);
  const other = openHomeChoices();
  assert.ok(other.save({ ...other.choices, watch: { visibility: "show", split: false, recent: false, row: { action: "details" } } }));
  await f.click();
  assert.deepEqual(f.requests, []);
});

test("only an admitted series Detail inventory can populate dates and counts on return to Home", async t => {
  const now = Date.now();
  const meta = { ...series, videos: series.videos.map((v, i) => ({
    ...v, released: new Date(now + (i - 1.5) * 86400000).toISOString(),
  })) };
  const f = await setup(t, meta);
  await f.click();
  f.detail.closeDetail();
  location.hash = "#/";
  const board = await import("../views/board.ts" + f.query);
  const reload = () => board.loadBoard(f.addons, board.renderBoardShell(document.getElementById("main"), f.addons));
  const before = f.requests.length;
  await reload();
  assert.match(cwCard().textContent, /2 aired left/);
  assert.match(cwCard().textContent, /Next.*in 1 day/);
  cwControl("latest").click();
  assert.match(cwCard().textContent, /Last aired/);
  f.local.removeItem("vortx.web.addons.v1");
  await reload();
  assert.doesNotMatch(cwCard().textContent, /aired left|Next/);
  assert.equal(f.requests.length, before);
});

test("a failed Home write leaves the action and filter intact, and filter buttons communicate the time limit", async t => {
  const f = await setup(t, movie);
  const button = cwControl("30");
  f.local.fault = (phase, key) => {
    if (phase === "before-set" && key.startsWith("vortx.web.home.v1.")) throw Error("No room");
  };
  button.click();
  assert.match(cwControl("status").textContent, /Could not save/);
  assert.equal(cwControl("all").getAttribute("aria-pressed"), "true");
  assert.equal(cwControl("play").getAttribute("aria-pressed"), "true");
  assert.deepEqual(f.requests, []);
  assert.equal(button.getAttribute("aria-label"), "Finish within 30 min");
  assert.equal(button.closest(".rail-section").querySelector("h2")?.id, "rail-cw");
});

test("a withdrawn Continue Watching source choice never exposes a stale listing or starts a play", async t => {
  const f = await setup(t, series);
  cwControl("options").click();
  cwControl("sources").click();
  f.card = cwCard();
  const pending = deferred();
  f.streams = pending.promise;
  f.card.click();
  await tick();
  assert.ok(f.host.querySelector("[data-cancel-resume]"));
  f.store.clearProgress(series.id, series.type);
  pending.resolve([media]);
  await tick();
  assert.deepEqual(f.plays, []);
  assert.equal(f.host.querySelector('[data-action="play-stream"]'), null);
  assert.equal(f.host.querySelector("[data-cancel-resume]"), null);
});

test("desktop movie picker waits for a deliberate source and can cancel during resolution", async t => {
  globalThis.__TAURI__ = { core: { invoke: () => assert.fail("No native command expected") } };
  t.after(() => { delete globalThis.__TAURI__; });
  const f = await setup(t, movie);
  cwControl("options").click();
  cwControl("sources").click();
  f.card = cwCard();
  const pending = deferred();
  f.streams = pending.promise;
  f.card.click();
  await tick();
  assert.equal(f.requests.at(-1), "/stream/movie/tt71.json");
  f.host.querySelector("[data-cancel-resume]").click();
  pending.resolve([media]);
  await tick();
  assert.equal(location.hash, "#/");
  assert.deepEqual(f.plays, []);
  assert.equal(f.host.querySelector('[data-action="play-stream"]'), null);
});

test("profile and installation events discard even an unread series projection before the next Home", async t => {
  const f = await setup(t, series);
  const board = await import("../views/board.ts" + f.query);
  const { continueRows, rememberContinueEpisodes } = await import("./continueView.ts" + f.query);
  board.initSavedPosters();
  const videos = series.videos.map((v, i) => ({ ...v, released: "2021-01-0" + (i + 1) }));
  const rows = f.store.continueWatching();
  for (const event of ["vortx:profile-changed", "vortx:addons-changed"]) {
    let checks = 0;
    rememberContinueEpisodes(series.id, videos, videos, new Set(), () => { checks++; return true; });
    const before = checks;
    window.dispatchEvent(new Event(event));
    const view = continueRows(rows, {}, null, () => new Set());
    assert.equal(view.facts.get(rows[0]).lastAir, undefined);
    assert.equal(checks, before, "discard the previous grant, even when this title was never mounted on Home");
  }
});

test("Home never inherits counts or dates from a Detail listing with a raw veto on a different episode", async t => {
  const f = await setup(t, series);
  const board = await import("../views/board.ts" + f.query);
  for (const patch of [{ live: true }, { behaviorHints: { isReleased: false } }, { series_id: "tt999" }, { video_id: "elsewhere" }]) {
    f.meta = { ...series, videos: series.videos.map((v, i) => ({
      ...v, released: "2026-01-0" + (i + 1), ...(i === 2 ? patch : {}),
    })) };
    location.hash = "#/detail/series/tt72";
    await f.detail.openDetail(f.host, f.addons, series.type, series.id);
    f.detail.closeDetail();
    location.hash = "#/";
    await board.loadBoard(f.addons, board.renderBoardShell(document.getElementById("main"), f.addons));
    assert.doesNotMatch(cwCard().textContent, /aired left|Next/, JSON.stringify(patch));
    assert.equal(f.requests.some(path => path.includes("/stream/")), false);
  }
});

test("an incomplete or withdrawn series response retires a prior complete Home inventory, including nested hints", async t => {
  const f = await setup(t, series);
  const board = await import("../views/board.ts" + f.query);
  const dated = series.videos.map((v, i) => ({ ...v, released: "2021-03-0" + (i + 1) }));
  const revisit = async patch => {
    f.meta = { ...series, videos: dated, ...patch };
    location.hash = "#/detail/series/tt72";
    await f.detail.openDetail(f.host, f.addons, series.type, series.id);
    f.detail.closeDetail();
    location.hash = "#/";
    await board.loadBoard(f.addons, board.renderBoardShell(document.getElementById("main"), f.addons));
    return cwCard().textContent;
  };
  assert.match(await revisit({ complete: true, hasMore: false }), /3 aired left/);
  for (const flag of [{ hasMore: true }, { partial: true }, { complete: false }, { isIncomplete: true },
    { withdrawn: true }, { private: true }, { is_available: false }, { has_more: true }, { isPrivate: true }]) {
    for (const patch of [flag, { behaviorHints: flag }]) assert.doesNotMatch(await revisit(patch), /aired left|Next/, JSON.stringify(patch));
  }
  assert.equal(f.requests.some(path => path.includes("/stream/")), false);
});

test("a local finish outside the listing makes a count unknown even with history recording off", async t => {
  const meta = { ...series, videos: series.videos.slice(0, 2).map((v, i) => ({ ...v, released: "2021-03-0" + (i + 1) })) };
  const f = await setup(t, meta);
  const board = await import("../views/board.ts" + f.query);
  f.store.recordProgress({ ...series, resumeId: "tt72:1:3" }, 120, 120);
  location.hash = "#/detail/series/tt72";
  await f.detail.openDetail(f.host, f.addons, series.type, series.id);
  f.detail.closeDetail();
  location.hash = "#/";
  await board.loadBoard(f.addons, board.renderBoardShell(document.getElementById("main"), f.addons));
  assert.doesNotMatch(cwCard().textContent, /aired left/);
  assert.match(cwCard().textContent, /S1E2/);
});

test("a full local finish log cannot prove a remaining count, while the verified date and progress still apply", async t => {
  const meta = { ...series, videos: Array.from({ length: 102 }, (_, i) => ({
    id: "tt72:1:" + (i + 1), episode: i + 1, season: 1, released: "2021-03-20",
  })) };
  const f = await setup(t, meta, "tt72:1:102");
  const board = await import("../views/board.ts" + f.query);
  const finish = ep => f.store.recordProgress({ ...series, resumeId: "tt72:1:" + ep }, 120, 120);
  for (let i = 1; i <= 99; i++) finish(i);
  location.hash = "#/detail/series/tt72";
  await f.detail.openDetail(f.host, f.addons, series.type, series.id);
  f.detail.closeDetail();
  location.hash = "#/";
  await board.loadBoard(f.addons, board.renderBoardShell(document.getElementById("main"), f.addons));
  cwControl("latest").click();
  assert.match(cwCard().textContent, /3 aired left/);
  for (const ep of [100, 101]) {
    finish(ep);
    assert.equal(f.store.webProgressTombstones().length, 100);
    assert.doesNotMatch(cwCard().textContent, /aired left/);
    assert.match(cwCard().textContent, /S1E102.*2 min left.*Last aired 2021-03-20/);
    assert.ok(cwCard().querySelector(".cw-progress"));
  }
  assert.equal(f.store.completedEpisodeIds(series.id, meta.videos.map(row => row.id)).size, 100);
});

const namedRow = (series, slot, stem, group = "pack", team = "-Crew") => {
  const name = (stem ?? (series ? "Seaside.S01E02" : "River.2024")) + ".720p.WEB-DL.x264" + team + ".mp4";
  return { name: "[RD+] 720p WEB-DL", description: name + "\nAudio: English",
    url: "https://media.invalid/copy/" + slot + "/" + encodeURIComponent(name),
    behaviorHints: { filename: name, videoSize: 876543210 + slot, bingeGroup: group } };
};

for (const meta of [series, movie]) for (const shape of [
  "same", "no group", "no bytes", "no label", "per file", "square team", "no team", "no file hint", "size badge",
  "alternate", "mismatched title", "bonus", "wrong address", "raw torrent", "other duration",
]) {
  test("only the named installed edition can repair a failed first source (" + meta.type + ", " + shape + ")", async t => {
    const f = await setup(t, meta);
    const rows = [1, 2].map(slot => {
      const row = namedRow(meta === series, slot,
        shape === "alternate" ? (meta === series ? "Seaside.1x02" : "River") : undefined,
        shape === "per file" ? "provider|" + String(slot).repeat(32) : "pack",
        shape === "square team" ? "[Crew]" : shape === "no team" ? "" : "-Crew");
      if (shape === "no group" || shape === "no bytes") delete row.behaviorHints.bingeGroup;
      if (shape === "no bytes") delete row.behaviorHints.videoSize;
      if (shape === "no label") delete row.description;
      if (shape === "no file hint") delete row.behaviorHints.filename;
      if (shape === "size badge") row.description += "\n[RD+] 835 MB";
      return row;
    });
    if (shape === "mismatched title") rows[1].description += "\n" + meta.name + " III 720p";
    if (shape === "bonus") rows[1].description += "\nSneak peek";
    if (shape === "wrong address") rows[1].url = rows[1].url.replace("S01E02", "S01E05").replace("2024","1999");
    if (shape === "raw torrent") rows[1].infoHash = "f".repeat(40);
    if (shape === "other duration") rows[1].behaviorHints.videoSize = 10000000;
    f.streams = rows;
    await f.click();
    assert.equal(f.plays.length, 1);
    const { url, options } = f.plays[0];
    const refused = ["mismatched title", "bonus", "wrong address", "raw torrent", "other duration"].includes(shape);
    const other = rows.find(row => row.url !== url);
    if (refused) assert.equal(url, rows[0].url);
    assert.deepEqual(options.continuity.copies?.(0, 0, "en") ?? [], refused ? [] : [other.url]);
  });
}

for (const problem of ["remake","unlabelled remake","Promo","Sneak.Peek","wrong description","trailer on exact",
                       "foreign file on exact","predecessor","proper","same filename"]) {
  test("Home binds the saved film and checks the listing before a shortcut (" + problem + ")", async t => {
    const file = "River.2024.720p.WEB-DL.x264-Crew.mp4";
    const original = {name:"[RD+] 720p WEB-DL", description:"Audio: English",
      url:"https://media.invalid/first/" + file + "?sig=old",
      behaviorHints:{filename:file,videoSize:876543210,bingeGroup:"service|"+"a".repeat(40)}};
    const before = await rememberPlay(t,movie,original);
    const f = await setup(t,movie,undefined,false,null,null,before.local);
    const item = structuredClone(original);
    if (problem.endsWith("remake")) item.behaviorHints.filename = file.replace("2024","1999");
    else if (problem === "Promo" || problem === "Sneak.Peek") item.behaviorHints.filename = file.replace("720p",problem+".720p");
    else if (problem === "predecessor") item.behaviorHints.filename = file.replace(".2024",".II.2024");
    else if (problem === "proper") item.behaviorHints.filename = file.replace("720p","PROPER.720p");
    else if (problem === "wrong description") item.description += "\nRiver (1999)";
    else if (problem === "trailer on exact") item.description += "\nOfficial trailer";
    else if (problem === "foreign file on exact") item.description += "\nOther.2024.720p.WEB-DL.x264-Crew.mp4";
    if (problem === "unlabelled remake") delete item.description;
    item.url = "https://media.invalid/first/" + item.behaviorHints.filename + "?sig=fresh";
    if (!problem.endsWith("on exact") && problem !== "same filename") item.behaviorHints.videoSize++;
    f.streams = [item];
    await f.click();
    if (["same filename","proper"].includes(problem)) {
      assert.equal(f.plays[0]?.url,item.url);
      assert.equal(f.plays[0]?.options.startSeconds,43);
    } else assert.equal(f.plays.length,0,"a changed film or promo requires an explicit choice");
  });
}

for (const meta of [series,movie]) for (const bytes of [true,false]) {
  test("Home rechecks a resolver member on a fresh signature and retains the saved position (" + meta.type + ", bytes " + bytes + ")", async t => {
    const row = (signature,team = "-Crew",audio = "English",account = "cfg") => {
      const copy = namedRow(meta === series,1,undefined,"service|main",team);
      copy.url = "https://media.invalid/resolve/realdebrid/" + account + "/" + "a".repeat(40) +
        "/null/0/" + copy.behaviorHints.filename + "?sig=" + signature;
      copy.description = "Audio: " + audio;
      if (!bytes) delete copy.behaviorHints.videoSize;
      return copy;
    };
    const before = await rememberPlay(t,meta,row("previous"));
    const f = await setup(t,meta,undefined,false,null,null,before.local);
    const next = row("fresh");
    f.streams = [row("unrelated","-Other","Italian"),row("account","-Crew","English","elsewhere"),next];
    await f.click();
    assert.equal(f.plays[0]?.url,next.url);
    assert.equal(f.plays[0].options.startSeconds,43);
    assert.doesNotMatch(JSON.stringify([...f.local.values].filter(([key])=>key.startsWith("vortx.web.continue-source."))),
      /Crew|realdebrid|previous|media\.invalid|cfg/);
    f.streams = [row("renewed")];
    assert.equal(await refreshFile(f.plays[0].options),f.streams[0].url);
  });
}

for (const [meta,title] of [[series,"Wolf Pack"],[series,"Extras"],[series,"Trailer Park Boys"],
  [series,"Interview with the Vampire"],[movie,"The Interview"],[movie,"A Complete Unknown"],[movie,"Bonus Track"]]) {
  test("Home and measured copies retain an exact catalogue title (" + title + ")", async t => {
    const item = {...meta,name:title};
    const row = n => namedRow(meta === series,n,title.replaceAll(" ",".") + (meta === series ? ".S01E02" : ".2024"),
      "provider|" + String(n).repeat(32));
    const before = await rememberPlay(t,item,row(1));
    const f = await setup(t,item,undefined,false,null,null,before.local);
    const [first,second] = [row(2),row(3)];
    f.streams = [first,second];
    await f.click();
    assert.equal(f.plays[0]?.options.startSeconds,43);
    const {url,options} = f.plays[0];
    assert.ok(options.directRecovery,title);
    const other = url === first.url ? second : first;
    assert.deepEqual(options.continuity.copies?.(1280,720,"en"),[other.url],title);
  });
}

test("Home never substitutes a resolver row from another service, account or member", async t => {
  const original = namedRow(true,1);
  original.url = "https://media.invalid/resolve/realdebrid/cfg/" + "a".repeat(40) +
    "/null/0/" + original.behaviorHints.filename;
  const before = await rememberPlay(t,series,original);
  const f = await setup(t,series,undefined,false,null,null,before.local);
  f.streams = [["/cfg/","/elsewhere/"],["/realdebrid/","/torbox/"],["/null/0/","/null/1/"]]
    .map(([from,to])=>({...original,url:original.url.replace(from,to)}));
  await f.click();
  assert.equal(f.plays.length,0);
});

for (const meta of [series,movie]) for (const change of [
  "reconfigured", "unavailable", "denied", "empty", "original wins", "other team", "episode or year", "lower", "duplicate",
  "foreign", "strict foreign", "strict unknown", "hide unknown", "hidden", "hidden original", "viewer",
]) {
  test("fresh installed release selection (" + meta.type + ", " + change + ")", async t => {
    const original = namedRow(meta === series,1);
    const before = await rememberPlay(t,meta,original);
    const alt = namedRow(meta === series,2,undefined,"another-pack",change === "other team" ? "-Other" : "-Crew");
    const edit = (from,to) => {
      alt.url = alt.url.replace(from,to);
      alt.description = alt.description.replace(from,to);
      alt.behaviorHints.filename = alt.behaviorHints.filename.replace(from,to);
      alt.name = alt.name.replace(from,to);
    };
    if (change === "lower") edit("720p","480p");
    if (change === "episode or year") edit(meta === series ? "S01E02" : "2024",meta === series ? "S01E03" : "1999");
    if (change.endsWith("foreign")) edit("English","Italian");
    if (change.endsWith("unknown")) delete alt.description;
    const other = change === "reconfigured" ? [] : change === "duplicate" ? [[alt],[{...alt,name:"conflict"}]] : [[alt]];
    const f = await setup(t,meta,undefined,false,null,null,before.local,
      change === "reconfigured" ? "https://new.invalid/manifest.json" : undefined,[],other);
    document.documentElement.style = { setProperty() {}, removeProperty() {} };
    const {updateSettings} = await import("./settings.ts" + f.query);
    const hidden = change === "hidden" || change === "hidden original";
    if (hidden) updateSettings({hideWords:"omit"});
    if (change.startsWith("strict")) updateSettings({audioLang:"en",preferredAudioOnly:true});
    if (change === "hide unknown") {
      const {sourcePreferenceEditor} = await import("./sourcePreferences.ts" + f.query);
      sourcePreferenceEditor().toggle("hideUnknownAudio");
    }
    const own = namedRow(meta === series,3);
    if (change === "hidden original") own.description += "\nomit";
    if (change === "hidden") alt.description += "\nomit";
    f.streams = change === "reconfigured" ? [alt] : ["original wins","hidden original"].includes(change) ? [own] : [];
    if (change === "unavailable" || change === "denied") {
      const read = globalThis.fetch;
      globalThis.fetch = (url,options) => new URL(url).hostname === "fixture.invalid" && new URL(url).pathname.includes("/stream/") ?
        Promise.resolve(new Response(null,{status:change === "denied" ? 403 : 503})) : read(url,options);
    }
    if (change === "viewer") {
      const pending = deferred();
      f.streams = pending.promise;
      await f.click();
      f.local.setItem("vortx.web.activeProfile.v1","other");
      pending.resolve([]);
      await tick();
    } else await f.click();
    if (["reconfigured","unavailable","empty","original wins","foreign","strict unknown"].includes(change)) {
      assert.equal(f.plays[0]?.url,change === "original wins" ? own.url : alt.url);
      assert.equal(f.plays[0].options.startSeconds,43);
      assert.notEqual(f.plays[0].url,original.url);
    } else assert.equal(f.plays.length,0);
  });
}

for (const change of ["same provider", "cross provider", "torrent", "measured floor"]) {
  test("an automatic resume keeps the watched picture and link transport (" + change + ")", async t => {
    const original = namedRow(true,1);
    const before = await rememberPlay(t,series,original);
    if (change === "measured floor") {
      const {url,options} = before.plays[0];
      options.onSourceOutcome(url,{kind:"played",width:1920,height:1080});
      const key = options.continueSource(url);
      assert.match(key,/:h1080$/);
      before.store.recordProgress(options.item,44,120,options.continuity.current,key);
    }
    const next = namedRow(true,2);
    const lower = {...next,name:"480p WEB-DL",description:next.description.replace("720p","480p"),
      behaviorHints:{...next.behaviorHints,filename:next.behaviorHints.filename.replace("720p","480p")},
      url:next.url.replace("720p","480p")};
    const f = await setup(t,series,undefined,false,null,null,before.local,
      change === "cross provider" ? "https://replacement.invalid/manifest.json" : undefined);
    f.streams = change === "torrent" ? [{name:"1080p",infoHash:"a".repeat(40),fileIdx:0}] :
      change === "measured floor" ? [next] : [lower];
    await f.click();
    assert.equal(f.plays.length,0);
  });
}

for (const shape of ["only wrong","both","one year","missing year","address","printed","numeric title"]) {
  test("automatic film choice checks the year directly after the complete title (" + shape + ")", async t => {
    const title = shape === "numeric title" ? "River 1999" : "River";
    const meta = {...movie,name:title,releaseInfo:shape === "missing year" ? undefined : "2024"};
    const f = await setup(t,meta);
    const name = title.replaceAll(" ",".");
    const wrong = namedRow(false,1,name + (shape === "one year" ? ".2023" : ".1998"));
    if (shape === "address" || shape === "printed") delete wrong.behaviorHints.filename;
    if (shape === "address") delete wrong.description;
    if (shape === "printed") wrong.url = "https://media.invalid/generic.mp4";
    const right = namedRow(false,2,name + ".2024");
    f.streams = shape === "both" ? [wrong,right] : [wrong];
    await f.click();
    const expected = shape === "both" ? right : ["one year","missing year"].includes(shape) ? wrong : undefined;
    assert.equal(f.plays[0]?.url,expected?.url);
    await f.detail.openDetail(f.host,f.addons,meta.type,meta.id);
    await tick();
    const watch = f.host.querySelector('[data-action="play-best"]');
    assert.equal(!!watch,!!expected);
    if (watch) {
      await f.detail.handleDetailClick(watch);
      assert.equal(f.plays.at(-1)?.url,expected.url);
    }
  });
}

test("Continue Watching accepts only complete old and current source choices", async t => {
  const f = await setup(t,movie);
  const source = n => Array.from({length:n},(_,i)=>String(i+1).repeat(64)).join(":");
  let index = 0;
  for (const [count,tag,valid] of [[1,"",true],[2,"",true],[3,"",true],[6,"",true],
    [2,":h720",true],[6,":h2160",true],[3,":h720",false],[4,"",false],[5,"",false],
    [6,":h-1",false],[6,":h999",false],[6,":h720:h1080",false]]) {
    const item = {...movie,id:"tt9" + ++index}, choice = source(count) + tag;
    f.store.recordProgress(item,43,120,()=>true,choice);
    assert.equal(f.store.cwSource("movie",item.id,item.id),valid ? choice : undefined);
  }
});
