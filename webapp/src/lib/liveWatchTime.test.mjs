import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { readFileSync } from "node:fs";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(name, context, next) {
  if (name.endsWith(".css")) return { url: "data:text/javascript,", shortCircuit: true };
  return next(name, context);
} });

const roster = [{ id: "first", name: "One" }, { id: "second", name: "Two" }];
const day = 86400000, now = Date.parse("2026-12-02T14:00:00Z");
const station = i => "station." + i.toString(16).padStart(64, "0") + "." + "a".repeat(64);
const live = local => [...local.values].filter(([key]) => key.includes(".watch-time"));
const base = "https://guide.example/manifest.json";
const addon = { transportUrl: base, manifest: { id: "channels", name: "Local", resources: ["catalog", "meta", "stream"],
  types: ["tv"], catalogs: [{ type: "tv", id: "stations" }] } };

async function page(profiles = roster, native) {
  const { local, query, vault } = await fresh();
  if (native) seedOwned(session(native));
  local.setItem("vortx.web.profiles.v1", JSON.stringify(profiles));
  local.setItem("vortx.web.activeProfile.v1", "first");
  local.setItem("vortx.web.addons.v1", JSON.stringify([base]));
  globalThis.HTMLElement = class extends EventTarget {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  Object.assign(document, { hidden: false, visibilityState: "visible", hasFocus: () => true });
  Object.assign(window, { localStorage: local, setInterval: () => 1, clearInterval() {} });
  Object.assign(location, { hash: "#/library", href: "https://app.example/#/library" });
  globalThis.CSS = { escape: String };
  const host = document.body.appendChild(document.createElement("main"));
  host.id = "main";
  vault.startSessionAuthority();
  const viewers = await import("./profiles.ts" + query);
  const store = await import("./store.ts" + query);
  const library = await import("../views/library.ts" + query);
  const archive = () => store.openWatchHistory(viewers.activeProfileId(), viewers.activeProfile().nativeBinding);
  const time = () => archive()?.openStats()?.liveTime();
  const find = key => host.querySelector("[data-" + key + "]");
  const click = key => {
    const button = find(key);
    assert.ok(button && !button.disabled && !button.closest("[hidden]"), "available " + key);
    button.focus();
    button.click();
  };
  function stats() {
    location.hash = "#/library";
    library.renderLibrary(host);
    click("stats-open");
  }
  return { local, query, viewers, store, archive, time, host, find, click, stats, dispose: library.disposeLibrary };
}

test("Stats counts explicit episode addresses once and explains what a history import cannot measure", async () => {
  const f = await page();
  const { historyFile } = await import("./watchHistoryFile.ts" + f.query);
  const series = { type: "series", metaId: "tt77", title: "Seasons", watchedAt: "2025-01-01T12:00:00Z",
    watched: true, offsetMs: 0, durationMs: 7200000, timesWatched: 999 };
  const rows = ["tt77", "tt77:234:98765", "tt77:0234:098765", "tt77:0:2"].map(videoId => ({ ...series, videoId }));
  await f.archive().preview(new TextEncoder().encode(historyFile(rows, "json"))).confirm();
  f.stats();
  assert.equal(f.find('stats-count="episodes"').textContent, "2");
  assert.equal(f.find('stats-count="records"').textContent, "4", "the calendar keeps all four original records");
  assert.match(f.find("stats-body").textContent, /genre totals.*unavailable/i);
  assert.doesNotMatch(f.find("stats-body").textContent, /7200000|999 hours/);
  assert.deepEqual(live(f.local), []);
  f.dispose();
});

test("Live is separately off by default, opt-in is viewer-local and clear invalidates every older play", async () => {
  const f = await page();
  const disabled = f.time();
  assert.equal(disabled.on, false);
  assert.equal(disabled.sink(station(1)), undefined);
  assert.deepEqual(live(f.local), []);
  assert.equal(disabled.change("enable"), true);
  const first = f.time();
  const sink = first.sink(station(1));
  assert.ok(sink(now, 2000));
  assert.equal(f.archive().enabled(), false);
  assert.deepEqual(f.archive().read().entries, []);
  assert.deepEqual(f.store.continueWatching(), []);
  assert.doesNotMatch(f.store.exportBackup(), /watch-time|station\./);
  assert.equal(first.change("erase"), true);
  assert.equal(f.time().on, true);
  assert.equal(sink(now + 1000, 1000), false);
  assert.equal(first.change("disable"), false, "a stale control cannot revoke a newer grant");
  const playing = f.time().sink(station(2));
  f.viewers.setActiveProfile("second");
  assert.equal(f.time().on, false);
  assert.equal(playing(now + 2000, 1000), false);
  assert.ok(f.time().change("enable"));
  assert.ok(f.time().sink(station(3))(now, 2500));
  f.viewers.setActiveProfile("first");
  assert.equal(playing(now + 3000, 1000), false);
  f.viewers.deleteProfile("second");
  assert.equal(live(f.local).length, 1, "only the first viewer's consent remains");
  await f.archive().clear();
  assert.deepEqual(live(f.local), [], "clear local history also retires consent");
});

test("UTC date boundaries, repeated channels, ties, overlap and inaccessible stations produce one ranked total", async () => {
  const f = await page(), { provideLiveChannels } = await import("./liveWatchTime.ts" + f.query);
  const names = new Map(Array.from({ length: 12 }, (_, i) => [station(i), "Station " + i]));
  provideLiveChannels(() => names);
  assert.ok(f.time().change("enable"));
  const time = f.time(), add = (id, at, ms) => assert.ok(time.sink(station(id))(at, ms));
  add(2, now - day * 30, 2000);
  add(2, now - day * 29, 3000);
  add(1, now - day * 7, 4000);
  add(1, now - day * 6, 1500);
  const midnight = Math.floor(now / day) * day;
  add(0, midnight + 500, 1500);
  add(0, now - 60000, 3000);
  add(0, now - 60000, 3000);
  assert.equal(time.read(1, now).total, 3500);
  assert.equal(time.read(7, now).total, 6000);
  assert.equal(time.read(30, now).total, 13000);
  assert.equal(time.read(0, now).total, 15000);
  assert.deepEqual(time.read(0, now).top.map(row => [row.name, row.ms]), [["Station 1", 5500], ["Station 2", 5000], ["Station 0", 4500]]);
  for (let i = 3; i < 12; i++) add(i, now - 50000 + i * 3000, 2000);
  names.delete(station(1));
  const all = time.read(0, now);
  assert.equal(all.total, 27500);
  assert.deepEqual(all.top.map(row => row.name), [2, 0, 3, 4, 5, 6, 7, 8].map(i => "Station " + i));
  names.clear();
  assert.equal(time.read(0, now).total, 0);
  assert.deepEqual(time.read(0, now).top, []);
  assert.equal(time.sink("https://private.invalid/secret"), undefined);
  assert.doesNotMatch(JSON.stringify(live(f.local)), /Station |https:|private|first|secret/);
});

test("damaged data stays erasable, quota and denied storage never grant a fresh play", async () => {
  const f = await page();
  f.local.fault = op => { if (op === "before-set") throw Error("full"); };
  assert.equal(f.time().change("enable"), false);
  assert.equal(f.time().on, false);
  f.local.fault = undefined;
  assert.ok(f.time().change("enable"));
  const before = f.time().sink(station(1));
  assert.ok(before(now, 2500));
  const file = live(f.local).find(([key]) => key.endsWith(".data"))[0];
  f.local.setItem(file, "{");
  assert.equal(f.time().read(0, now), undefined);
  assert.equal(before(now + 1000, 1000), false);
  assert.ok(f.time().change("disable"));
  assert.deepEqual(live(f.local), []);
  f.local.fault = (op, key) => { if (op === "get" && key.includes("watch-time")) throw Error("denied"); };
  assert.equal(f.time(), undefined);
});

test("a closed, PIN, restricted or Kids viewer cannot write through captured consent", async () => {
  for (const flags of [{ pin: "set" }, { restricted: true }, { kids: true }, { maturityCeiling: 10 }]) {
    const f = await page();
    assert.ok(f.time().change("enable"));
    const sink = f.time().sink(station(1));
    f.local.setItem("vortx.web.profiles.v1", JSON.stringify([{ ...roster[0], ...flags }]));
    assert.equal(sink(now, 1000), false);
    assert.equal(f.time(), undefined);
    f.local.setItem("vortx.web.profiles.v1", JSON.stringify(roster));
    assert.equal(sink(now + 1000, 1000), false);
  }
});

test("only advancing foreground playback contributes monotonic time, never seeks, stalls or disconnected media", async t => {
  const f = await page(), { measureLiveTime } = await import("./liveWatchTime.ts" + f.query);
  const video = Object.assign(f.host.appendChild(document.createElement("video")), {
    paused: false, ended: false, readyState: 4, videoWidth: 1280, videoHeight: 720,
    playbackRate: 1, currentTime: 42, remote: { state: "disconnected" },
  });
  let at = now, elapsed = 0, recorded = 0, allowed = true;
  t.mock.method(Date, "now", () => at);
  t.mock.method(performance, "now", () => elapsed);
  const signal = new AbortController();
  measureLiveTime(video, signal.signal, () => allowed, (wall, ms) => { assert.equal(wall, at); recorded += ms; return true; });
  const emit = name => video.dispatchEvent(new FakeEvent(name));
  const step = (duration = 1000, forward = duration / 1000, wall = duration) => {
    elapsed += duration;
    at += wall;
    video.currentTime += forward;
    emit("timeupdate");
  };
  step();
  assert.equal(recorded, 0);
  emit("playing"); step(); step();
  assert.equal(recorded, 2000);
  step(1000, 4000); step(1000, 0); step(20000); step(1000, 1, 80000);
  assert.equal(recorded, 2000);
  for (const event of ["waiting", "pause", "seeking", "ended", "emptied", "error"]) {
    emit(event); step(); emit("playing");
    assert.equal(recorded, 2000, event);
  }
  for (const flag of [{ paused: true }, { seeking: true }, { readyState: 1 }, { ended: true }, { error: {} },
    { remote: { state: "connected" } }, { webkitCurrentPlaybackTargetIsWireless: true }]) {
    const field = Object.keys(flag)[0], old = video[field];
    Object.assign(video, flag); step(); video[field] = old; emit("playing");
  }
  document.hidden = true; step(); document.hidden = false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  step();
  assert.equal(recorded, 2000);
  video.playbackRate = 2; emit("playing"); step(2000, 4);
  assert.equal(recorded, 4000, "2x playback still measures only the viewer's elapsed time");
  allowed = false; step();
  signal.abort(); allowed = true; emit("playing"); step();
  assert.equal(recorded, 4000);
});

test("the guide admits one installation and Stats resolves only visible labels, including on TV Back", async t => {
  const f = await page();
  t.mock.method(Date, "now", () => now);
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts" + f.query);
  const { LiveLineup } = await import("./liveLineup.ts" + f.query);
  const { channelsFrom, purgeAllLiveMemory } = await import("./liveGuide.ts" + f.query);
  const items = [{ id: "a", name: "Coast <b>News</b>", type: "tv" }, { id: "b", name: "Private", type: "tv", hidden: true }];
  const open = async () => {
    globalThis.fetch = async url => {
      assert.ok(url.startsWith("https://guide.example/catalog/"));
      return Object.defineProperty(Response.json({ metas: items }), "url", { value: url });
    };
    location.hash = "#/live";
    renderLive(f.host, [addon]);
    await loadLive([addon]);
    globalThis.fetch = () => assert.fail("Stats must never ask a provider for a label");
    const links = f.host.querySelectorAll('[aria-labelledby="live-all"] a');
    return i => { location.hash = links[i].getAttribute("href"); return liveChannelLookup("tv", items[i].id); };
  };
  Object.assign(window, { webOS: {} });
  globalThis.requestAnimationFrame = () => 0;
  globalThis.MutationObserver = class { observe() {} };
  globalThis.getComputedStyle = () => ({ visibility: "visible" });
  const { initTvPlatform } = await import("./tvnav.ts" + f.query);
  initTvPlatform();
  f.stats();
  assert.ok(f.find("live-time-enable"));
  f.click("live-time-enable");
  assert.equal(document.activeElement, f.find("live-time-disable"));
  f.dispose();
  const tune = await open();
  assert.equal(tune(1).watchTime?.(base), undefined);
  const first = tune(0);
  assert.equal(first.watchTime("https://other.invalid/manifest.json"), undefined);
  const sink = first.watchTime(base);
  assert.ok(sink(now, 2000));
  assert.doesNotMatch(JSON.stringify(live(f.local)), /Coast|guide.example|manifest|Private/);
  f.stats();
  const top = f.find("live-time-top");
  assert.match(top.textContent, /Coast <b>News<\/b>/);
  assert.equal(top.querySelector("b"), null);
  assert.equal(f.find("live-time-total").textContent, "2s");
  assert.match(f.find("stats-body").textContent, /No dated records.*Live TV/s, "empty history describes the on-demand section only");
  for (const range of [7, 30, 0, 1]) {
    const button = f.find('live-time-range="' + range + '"');
    button.focus();
    button.dispatchEvent(keydown("Enter"));
    assert.equal(document.activeElement.getAttribute("aria-pressed"), "true");
  }
  f.click("live-time-erase");
  document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode: 461 }));
  assert.equal(document.activeElement, f.find("live-time-erase"), "Back cancels erasure");
  assert.equal(f.find("live-time-total").textContent, "2s");
  const lineup = new LiveLineup(f.local, f.store.sourcePreferenceProfile(), base, () => true, addon.manifest.id);
  const stations = channelsFrom([{ addonBase: base, items }]);
  const draft = lineup.draft(stations);
  draft.toggleChannel(stations[0]);
  assert.ok(lineup.save(draft));
  window.dispatchEvent(Object.assign(new Event("storage"), { key: lineup.key }));
  assert.doesNotMatch(f.host.textContent, /Coast/);
  f.click("stats-open");
  assert.doesNotMatch(f.host.textContent, /Coast/);
  assert.equal(f.find("live-time-total").textContent, "0s");
  f.click("live-time-erase"); f.click("live-time-confirm");
  assert.equal(f.time().on, true);
  f.click("live-time-disable"); f.click("live-time-confirm");
  assert.equal(f.time().on, false);
  assert.deepEqual(live(f.local), []);
  assert.ok(f.time().change("enable"));
  purgeAllLiveMemory();
  assert.equal(f.time().on, false);
  f.dispose();
});

for (const veto of ["", "/catalog/", "/meta/", "/stream/"]) test(
  "Detail grants live time to the chosen channel only and retires it with the source or route " + (veto || "control"), async t => {
  const f = await page();
  t.mock.method(Date, "now", () => now);
  const player = `
    let token=0;
    export const currentPlayToken=()=>token, isPlayerOpen=()=>!!globalThis.timePlay,
      play=async(url,title,options)=>{token++;globalThis.timePlay=options;},
      close=()=>{token++;globalThis.timePlay=undefined;},
      dismissPlayerSurface=()=>false, setSkipSegments=()=>{};`;
  const hook = registerHooks({ resolve(name, context, next) {
    if (name === "../lib/player" && context.parentURL?.includes("/views/detail.ts"))
      return { url: "data:text/javascript," + encodeURIComponent(player), shortCircuit: true };
    return next(name, context);
  } });
  t.after(() => { hook.deregister(); delete globalThis.timePlay; });
  const station = { id: "news", name: "News", type: "tv", videos: [
    { id: "later", title: "Private slot", released: new Date(now + 1500).toISOString(), private: true },
  ] };
  globalThis.requestAnimationFrame = () => 0;
  globalThis.fetch = async url => {
    assert.equal(new URL(url).hostname, "guide.example");
    const data = url.includes("/catalog/") ? { metas: [station] } : url.includes("/meta/") ? { meta: station }
      : { streams: [{ url: "https://media.example/news.m3u8", name: "Live 720p" }] };
    const headers = veto && url.includes(veto) ? { "X-Visible": "false" } : {};
    return Object.defineProperty(Response.json(data, { headers }), "url", { value: url });
  };
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts" + f.query);
  const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts" + f.query);
  const detail = document.body.appendChild(document.createElement("div"));
  detail.className = "active";
  const action = name => detail.querySelector('[data-action="' + name + '"]');
  assert.ok(f.time().change("enable"));
  location.hash = "#/live";
  renderLive(f.host, [addon]);
  await loadLive([addon]);
  location.hash = f.host.querySelector('[data-action="live-open"]').getAttribute("href");
  await openDetail(detail, [addon], "tv", station.id, undefined, liveChannelLookup("tv", station.id));
  await new Promise(resolve => setImmediate(resolve));
  if (!action("play-stream")) await handleDetailClick(action("toggle-sources"));
  await handleDetailClick(action("play-stream"));
  await new Promise(resolve => setImmediate(resolve));
  const sink = globalThis.timePlay.liveWatchTime;
  if (veto) {
    assert.equal(!!sink?.(now, 1000), false);
    closeDetail();
    return;
  }
  assert.ok(sink(now, 1000));
  assert.equal(sink(now + 2000, 1000), false, "do not cross into a restricted programme");
  location.hash = "#/library";
  assert.equal(sink(now + 1000, 1000), false);
  closeDetail();
  assert.equal(sink(now + 2000, 1000), false);
  assert.deepEqual(f.store.continueWatching(), []);
});

test("an admitted account viewer keeps local consent only while its native roster slot remains unrestricted", async () => {
  const source = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document;
  const native = source.nativeSync, id = native.ownerProfileId;
  const viewer = native.profiles[id].profile ?? native.profiles[id];
  viewer.parental = { kids: false };
  const f = await page(roster, native.scope.slice(8));
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + f.query);
  function receive() {
    const view = projectNativeSync(source);
    f.store.setNativeAccountProjection(view);
    f.viewers.setNativeProfiles(view.scope, view.profiles.map(row => ({
      ...row, look: {}, restricted: row.locked || row.pending || row.kids,
    })));
    f.local.setItem("vortx.web.activeProfile.v1." + view.scope, id);
  }
  receive();
  assert.ok(f.time().change("enable"));
  const save = f.time().sink(station(1));
  assert.ok(save(now, 1000));
  receive();
  assert.equal(live(f.local).length, 2);
  assert.ok(f.time().on);
  viewer.parental.maturityCeiling = 12;
  receive();
  assert.equal(f.time(), undefined);
  assert.equal(save(now + 1000, 1000), false);
  assert.deepEqual(live(f.local), []);
  delete viewer.parental.maturityCeiling;
  receive();
  assert.equal(f.time().on, false);
});

test("a full device log evicts the oldest channel-day and excludes malformed or duplicate totals", async () => {
  const f = await page();
  const { provideLiveChannels } = await import("./liveWatchTime.ts" + f.query);
  provideLiveChannels(ids => new Map([...ids].map(id => [id, "Channel"])));
  assert.ok(f.time().change("enable"));
  const time = f.time();
  assert.ok(time.sink(station(0))(now, 1000));
  const [key, raw] = live(f.local).find(([key]) => key.endsWith(".data"));
  const data = JSON.parse(raw);
  const date = Math.floor(now / day);
  data.rows = Array.from({ length: 1024 }, (_, i) => [date, station(i), 1000]);
  f.local.setItem(key, JSON.stringify(data));
  assert.ok(time.sink(station(1024))(now + 1000, 1000));
  const rows = JSON.parse(f.local.getItem(key)).rows;
  assert.equal(rows.length, 1024);
  assert.equal(rows[0][1], station(1));
  assert.equal(rows.at(-1)[1], station(1024));
  assert.equal(time.read(0, now + 1000).total, 1024000);
  for (const wrong of [[date, station(1024), 1000], [date, station(0), day], [date, "private", 100], [date + 1, station(0), 100]]) {
    f.local.setItem(key, JSON.stringify({ ...data, rows: [wrong, rows.at(-1)] }));
    assert.equal(time.read(0, now + 1000), undefined);
  }
  assert.equal(time.change("erase"), true, "a damaged file can be forgotten");
  assert.equal(f.time().read(0, now).total, 0);
});

test("Stats gives every visible channel a unique, accessible rank and drops names on a changed account projection", async t => {
  const f = await page(), { provideLiveChannels } = await import("./liveWatchTime.ts" + f.query);
  t.mock.method(Date, "now", () => now);
  const names = new Map(Array.from({ length: 9 }, (_, i) => [station(i), "Test label " + i]));
  provideLiveChannels(() => names);
  assert.ok(f.time().change("enable"));
  for (let i = 0; i < 9; i++) assert.ok(f.time().sink(station(i))(now - (8 - i) * 2000, 1000));
  f.stats();
  const ranks = f.find("live-time-top").querySelectorAll("li");
  assert.equal(ranks.length, 8);
  assert.deepEqual(ranks.map(row => row.getAttribute("value")), ["1", "2", "3", "4", "5", "6", "7", "8"]);
  assert.equal(f.find("live-time-total").getAttribute("aria-label"), "9 seconds");
  names.clear();
  window.dispatchEvent(new Event("vortx:account-sync-changed"));
  assert.doesNotMatch(f.host.textContent, /Test label/);
  f.dispose();
});

test("if a partial erase fails, the viewer can retry deletion without enabling tracking", async () => {
  const f = await page();
  assert.ok(f.time().change("enable"));
  assert.ok(f.time().sink(station(0))(now, 1000));
  f.stats();
  f.click("live-time-disable");
  f.local.fault = (op, key) => { if (op === "before-remove" && key.endsWith(".data")) throw Error("denied"); };
  f.click("live-time-confirm");
  assert.equal(f.time().on, false);
  f.local.fault = undefined;
  assert.ok(f.find("live-time-retry"));
  f.click("live-time-retry");
  assert.deepEqual(live(f.local), []);
  assert.equal(f.time().on, false);
  f.dispose();
});
