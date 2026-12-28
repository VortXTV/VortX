import test, { afterEach, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { getEventListeners, setMaxListeners } from "node:events";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// The real settings, detail, HTML player and native controls. No provider, media or account requests.
const f = globalThis.advisoriesFixture = {};
const mocks = {
  "../lib/addon": `const f=globalThis.advisoriesFixture;
    export const fetchMeta=async()=>f.meta, fetchSimilar=async()=>[], fetchSubtitles=async()=>[],
      fetchStreams=async a=>a.length ? [{transportUrl:a[0].transportUrl, addonName:"Fixture", streams:f.streams}] : [];`,
  "../lib/skip": "export const fetchSkipSegments=async()=>[];",
  "../lib/trailer": "export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>'en';",
  "../lib/account": "export const currentSession=()=>null,accountSyncStatus=()=>({}),signOut=()=>{},retryAccountSync=()=>{};",
  "../lib/controllerInput": "export const connectedControllerFamily=()=>null;",
  "./board": "export const posterCard=()=>'';",
};
registerHooks({ resolve(specifier, context, next) {
  let code = /views\/(settings|detail)\.ts$/.test(context.parentURL) && mocks[specifier];
  if (context.parentURL?.endsWith("/lib/nativePlayer.ts") && specifier === "./desktop") code = `
    const f=globalThis.advisoriesFixture;
    export const torrentFile=row=>row, nativePlaybackOwned=()=>true, captureNativePlayback=()=>()=>true,
      captureNativeSound = () => undefined, captureNativeTracks = () => undefined, captureNativeReplay=()=>undefined, playTorrent=async()=>true, stopTorrent=async()=>{}, seekNative=async()=>{},
      setNativePaused=async()=>{}, nativeStatus=async()=>({state:"playing"}),
      onNativeProgress=async cb=>{ f.progress=cb;return ()=>{}; };`;
  return code ? { url: "data:text/javascript," + encodeURIComponent(code), shortCircuit: true } : next(specifier, context);
} });
const timers = new Map();
let nextTimer = 1;
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout(fn, ms) { timers.set(++nextTimer, { fn, ms }); return nextTimer; },
  clearTimeout(id) { timers.delete(id); }, setInterval() { return ++nextTimer; }, clearInterval() {},
});
setMaxListeners(32, window);
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement, createElement: tag => {
  if (tag === "video") return Object.assign(new dom.FakeElement("video"), {
    currentTime: 0, duration: 1800, muted: false, volume: 1, readyState: 4, textTracks: [],
    videoWidth: 1920, videoHeight: 1080, playbackRate: 1, paused: true, ended: false, seeking: false,
    buffered: { length: 0 }, load() {}, canPlayType() { return ""; },
    play() { this.paused = false; fire(this, "play"); return Promise.resolve(); },
    pause() { this.paused = true; fire(this, "pause"); },
  });
} });
globalThis.document = dom.document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.location = { hash: "#/", search: "?tv=1", origin: "https://example.invalid", href: "https://example.invalid/" };
globalThis.MutationObserver = class { observe() {} };
globalThis.requestAnimationFrame = () => 1;
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.fetch = async () => { f.outbound++; throw Error("Unexpected request"); };
const provider = "https://provider.invalid/manifest.json";
const addon = { transportUrl: provider, manifest: { id: "fixture", name: "Fixture", resources: ["stream"] } };
const movie = { id: "tt722", type: "movie", name: "Secret title", contentAdvisories: [
  { category: "Violence", severity: "Moderate", description: "Untrusted notes" },
  { category: "Language", severity: "Severe", spoiler: true },
] };
const profilesKey = "vortx.web.profiles.v1", activeKey = "vortx.web.activeProfile.v1";
const normal = { id: "v", name: "Viewer", avatar: "V", look: {} };
const roster = [normal, { ...normal, id: "v2" }];
localStorage.setItem(profilesKey, JSON.stringify(roster));
localStorage.setItem(activeKey, "v");
localStorage.setItem("vortx.web.addons.v1", JSON.stringify([provider]));
(await import("./vault.ts")).startSessionAuthority();
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { renderSettings, handleSettingsClick, disposeSettingsHistory } = await import("../views/settings.ts");
const player = await import("./player.ts");
const native = await import("./nativePlayer.ts");
const { controllerNavigate, initTvPlatform } = await import("./tvnav.ts");
const { exportBackup } = await import("./store.ts");
const append = id => {
  const root = document.body.appendChild(document.createElement("div"));
  root.id = id;
  return root;
};
const settings = append("main"), detail = append("detail-host"), host = append("player");
detail.className = "active";
host.className = "hidden";
initTvPlatform();
settings.addEventListener("click", e => handleSettingsClick(e.target));
detail.addEventListener("click", e => { void handleDetailClick(e.target); });
const settle = () => new Promise(resolve => setImmediate(resolve));
const fire = (node, type) => node.dispatchEvent(new FakeEvent(type));
const action = (name, extra = "") => document.body.querySelector(`[data-action="${name}"]${extra}`);
const press = node => { assert.ok(node, "control rendered"); node.focus(); node.click(); };
const enable = () => {
  renderSettings(settings);
  const toggle = action("toggle-advisories");
  assert.equal(toggle?.getAttribute("aria-checked"), "false", "opt-in starts off");
  press(toggle);
  assert.equal(action("toggle-advisories")?.getAttribute("aria-checked"), "true");
};
async function open(meta = movie, id = meta.id) {
  f.meta = meta;
  await openDetail(detail, [addon], meta.type, id);
  await settle();
}
const panel = () => detail.querySelector(".content-advisories");
const notice = () => host.querySelector(".advisory-notice");
const video = () => host.querySelector("video");
async function play() {
  await handleDetailClick(action("play-best"));
  await settle();
  assert.ok(video());
  assert.equal(notice(), null, "no notice on play request or initial load");
  fire(video(), "loadedmetadata");
  fire(video(), "playing");
}
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
const keys = () => [...localStorage.values].filter(([key]) => key.includes("advisories"));
beforeEach(() => {
  f.outbound = 0;
  f.streams = ["a", "b"].map(file => ({ url: "https://media.invalid/" + file, name: "1080p English" }));
  for (const [key] of keys()) localStorage.removeItem(key);
  localStorage.setItem(profilesKey, JSON.stringify(roster));
  localStorage.setItem(activeKey, "v");
  timers.clear();
});
afterEach(async () => {
  localStorage.fault = undefined;
  if (f.progress) { await native.closeNative(); delete f.progress; }
  player.close();
  closeDetail();
  disposeSettingsHistory();
  settings.textContent = "";
  document.activeElement = document.body;
  assert.equal(f.outbound, 0);
});

test("opt-in, labels, spoiler reveal, settings filters and detail-only duration", async () => {
  await open();
  assert.equal(panel(), null);
  assert.equal(keys().length, 0);
  enable();
  await open();
  assert.match(panel().textContent, /Selected metadata/);
  assert.match(panel().textContent, /Violence · Moderate/);
  assert.doesNotMatch(panel().innerHTML, /Language|Severe|Untrusted notes/);
  press(action("advisory-reveal"));
  assert.match(panel().textContent, /Language · Severe/);
  press(action("advisory-reveal"));
  assert.doesNotMatch(panel().textContent, /Language/);
  press(action("advisory-category", '[data-category="violence"]'));
  press(action("advisory-seconds", '[data-seconds="0"]'));
  await open();
  assert.doesNotMatch(panel().textContent, /Violence/);
  await play();
  assert.equal(notice(), null);
  assert.doesNotMatch(exportBackup(), /advisories|Severe|Untrusted notes/);
});

test("only exact advisory links or explicit categories count, never ratings, descriptions or conflicts", async () => {
  enable();
  await open({ ...movie, imdbRating: "9", description: "Severe violence", genres: ["Violence"],
    contentAdvisories: [{ category: "Language", severity: "Bad" }, { category: "Violence", severity: "Mild" },
      { category: "Violence", severity: "Severe" }, { category: "Sex and nudity", severity: "Mild", spoiler: "no" }],
    links: [{ category: "Genre", name: "Violence: Severe" }, { category: "Content advisory", name: "Language: Severe <img>" }] });
  assert.match(panel().textContent, /Unavailable/);
  assert.doesNotMatch(panel().innerHTML, /Violence|Language|<img|Mild|Severe|9/);
  await open({ ...movie, contentAdvisories: undefined, links: [{ category: "Content advisories", name: "Substances: Mild" }] });
  assert.match(panel().textContent, /Substances · Mild/);
  await open(movie, "tt723");
  assert.equal(panel(), null);
  await open({ ...movie, behaviorHints: { isLive: true } });
  assert.equal(panel(), null);
});

test("series and episode guides are independent and never follow another ID, coordinate or viewer", async () => {
  enable();
  const series = { ...movie, type: "series", videos: [1, 2].map(episode => ({
    id: "opaque-" + episode, season: 1, episode,
    ...(episode === 2 ? { parentsGuide: [{ category: "Profanity", severity: "Moderate" }] } : {}),
  })) };
  const episode = async index => {
    const card = detail.querySelectorAll(".episode")[index];
    press(card);
    if (card.isConnected) press(card); // Spoiler-safe mode consumes the first activation.
    await settle();
  };
  await open(series);
  assert.match(panel().textContent, /Violence · Moderate/);
  await episode(0);
  assert.match(panel().textContent, /Unavailable/);
  press(action("advisory-edit"));
  press(action("advisory-level", '[data-category="violence"]'));
  assert.equal(document.activeElement, action("advisory-level", '[data-category="violence"]'));
  assert.match(panel().textContent, /Personal guide[\s\S]*Violence · Mild/);
  assert.doesNotMatch(JSON.stringify(keys()), /opaque-|tt722|Secret title|provider.invalid/);
  document.activeElement.dispatchEvent(keydown("", { keyCode: 461 }));
  assert.equal(action("advisory-edit").getAttribute("aria-expanded"), "false");
  assert.equal(document.activeElement, action("advisory-edit"));
  await open(series);
  await episode(0);
  assert.match(panel().textContent, /Violence · Mild/);
  await open(series);
  await episode(1);
  assert.match(panel().textContent, /Language · Moderate/);
  assert.doesNotMatch(panel().textContent, /Violence/);
  await open({ ...series, videos: [{ id: "opaque-1", season: 2, episode: 1 }] });
  await episode(0);
  assert.match(panel().textContent, /Unavailable/);
  const stale = action("advisory-edit");
  const before = keys();
  localStorage.setItem(activeKey, "v2");
  storage(activeKey);
  assert.equal(panel(), null);
  stale.click();
  await open();
  assert.equal(panel(), null);
  assert.deepEqual(keys(), before);
});

for (const key of ["Escape", 461, 10009, "controller", "button", "timeout"]) {
  test("real first playback, no focus theft or repeats, dismissal by " + key, async () => {
    enable();
    press(action("advisory-seconds", '[data-seconds="5"]'));
    await open();
    await play();
    const v = video();
    assert.ok(notice());
    assert.match(notice().textContent, /Violence · Moderate/);
    assert.doesNotMatch(notice().innerHTML, /Language|Severe|Secret title/);
    assert.equal(notice().contains(document.activeElement), false);
    assert.equal(v.paused, false);
    if (key === "timeout") [...timers.values()].find(t => t.ms === 5000).fn();
    else if (key === "button") press(notice().querySelector("button"));
    else if (key === "controller") assert.ok(controllerNavigate("back"));
    else document.body.dispatchEvent(typeof key === "number" ? keydown("", { keyCode: key }) : keydown(key));
    assert.equal(notice(), null);
    assert.equal(video(), v);
    assert.equal(v.paused, false);
    v.currentTime = 0;
    fire(v, "playing");
    assert.equal(notice(), null);
    player.close();
    await play();
    assert.equal(notice(), null, "same detail and source selection session");
    await open({ ...movie, id: "tt723" });
    await play();
    assert.ok(notice(), "new title");
    localStorage.setItem(profilesKey, JSON.stringify([{ ...normal, kids: true }]));
    storage(profilesKey);
    assert.equal(panel(), null);
    assert.equal(notice(), null);
  });
}

test("private and restricted viewers leave no visible or saved guide", async () => {
  enable();
  await open();
  const before = keys();
  press(action("private-playback"));
  assert.equal(panel(), null);
  await play();
  assert.equal(notice(), null);
  assert.equal(panel() == null, true, "the underlying detail view stays redacted until Back");
  assert.deepEqual(keys(), before);
  player.close();
  assert.ok(panel(), "Back restores the normal guide");
  for (const flags of [{ kids: true }, { restricted: true }, { parental: { maturityCeiling: 12 } }]) {
    localStorage.setItem(profilesKey, JSON.stringify([{ ...normal, ...flags }]));
    storage(profilesKey);
    renderSettings(settings);
    assert.equal(action("toggle-advisories"), null);
    await open();
    assert.equal(panel(), null);
  }
});

test("quota failure does not claim success and malformed storage stays untouched", async () => {
  enable();
  await open();
  press(action("advisory-edit"));
  const before = keys();
  localStorage.fault = (op, key) => { if (op === "before-set" && key.includes("advisories")) throw Error("quota"); };
  press(action("advisory-level", '[data-category="violence"]'));
  assert.match(panel().textContent, /could not save/i);
  assert.deepEqual(keys(), before);
  localStorage.fault = undefined;
  localStorage.setItem(before[0][0], "{future");
  storage(before[0][0]);
  assert.equal(panel(), null);
  await open();
  assert.equal(panel(), null);
  assert.equal(keys()[0][1], "{future");
});

test("native desktop requires session-bound playback evidence and releases its notice on Escape", async () => {
  enable();
  const { detailAdvisories } = await import("../views/contentAdvisories.ts");
  const guide = detailAdvisories(movie, () => true);
  await native.playNative({ infoHash: "a".repeat(40) }, "Synthetic", { item: movie, advisory: guide.start(null) });
  const sample = { positionMs: 2000, durationMs: 90000 };
  assert.equal(notice(), null);
  f.progress(sample, false);
  f.progress({ ...sample, positionMs: 0 }, true);
  assert.equal(notice(), null);
  f.progress(sample, true);
  assert.match(notice().textContent, /Violence · Moderate/);
  document.body.dispatchEvent(keydown("Escape"));
  assert.equal(notice(), null);
  assert.ok(host.querySelector(".native-transport"));
  f.progress(sample, true);
  assert.equal(notice(), null);
  guide.retire();
});

test("a source replacement preserves first-start state, while a failed source spends no notice", async () => {
  enable();
  await open();
  await handleDetailClick(action("play-best"));
  const first = video();
  fire(first, "error");
  await settle();
  // The player offers sources after an unmeasured failure. Choose another row explicitly.
  assert.equal(video(), null);
  const rows = () => detail.querySelectorAll('[data-action="play-stream"]');
  assert.equal(rows().length, 2);
  await handleDetailClick(rows()[1]);
  await settle();
  const fallback = video();
  assert.ok(fallback);
  assert.notEqual(fallback, first);
  assert.equal(notice(), null);
  fire(fallback, "loadedmetadata");
  fire(fallback, "playing");
  assert.ok(notice());
  fire(first, "playing");
  assert.equal(host.querySelectorAll(".advisory-notice").length, 1);
  player.close();
  if (!rows().length) press(action("toggle-sources"));
  await handleDetailClick(rows()[0]);
  await settle();
  assert.ok(video());
  fire(video(), "loadedmetadata");
  fire(video(), "playing");
  assert.equal(notice(), null);
});

test("a filtered personal spoiler remains hidden in the editor, even after reopening", async () => {
  enable();
  await open();
  press(action("advisory-edit"));
  press(action("advisory-level", '[data-category="frightening"]'));
  press(action("advisory-spoiler", '[data-category="frightening"]'));
  assert.doesNotMatch(panel().textContent, /Frightening scenes · Mild/);
  renderSettings(settings);
  press(action("advisory-category", '[data-category="frightening"]'));
  await open();
  press(action("advisory-edit"));
  assert.doesNotMatch(panel().textContent, /Frightening scenes · Mild/);
  press(action("advisory-reveal"));
  assert.match(panel().textContent, /Frightening scenes · Mild/);
});

test("retire mounted settings on a child switch, reject stale controls and keep stale writes out of other profiles", async () => {
  enable();
  const stale = action("toggle-advisories");
  const before = keys();
  localStorage.setItem(profilesKey, JSON.stringify([{ ...normal, kids: true }]));
  storage(profilesKey);
  assert.equal(action("toggle-advisories") == null, true);
  stale.click();
  assert.deepEqual(keys(), before);
});

test("an advisory cannot be attached to a different playback item", async () => {
  enable();
  const { detailAdvisories } = await import("../views/contentAdvisories.ts");
  const guide = detailAdvisories(movie, () => true);
  const other = { ...movie, id: "tt800" };
  await player.play("https://media.invalid/movie", "Other", { item: other, advisory: guide.start(null) });
  fire(video(), "loadedmetadata");
  fire(video(), "playing");
  assert.equal(notice() == null, true);
  guide.retire();
});


test("loading and disposing views leaves no extra storage observers", async () => {
  const count = () => getEventListeners(window, "storage").length;
  const before = count();
  await open();
  const detailDelta = count() - before;
  closeDetail();
  enable();
  const mounted = count();
  renderSettings(settings);
  assert.equal(count(), mounted);
  await open();
  assert.equal(count(), mounted + detailDelta, "reuse Detail's existing storage observer");
  closeDetail();
  disposeSettingsHistory();
  assert.equal(count(), before);
});

test("explicit alternate spoiler markers never reveal category or severity without consent", async () => {
  enable();
  await open({ ...movie, contentAdvisories: [
    { category: "Violence", severity: "Moderate", isSpoiler: true },
    { category: "Violence", severity: "Moderate", spoiler: false },
  ] });
  assert.doesNotMatch(panel().textContent, /Violence|Moderate/);
  press(action("advisory-reveal"));
  assert.match(panel().textContent, /Violence · Moderate/);
  await play();
  assert.doesNotMatch(notice().textContent, /Violence|Moderate/);
});

test("episode media uses only its own observations and leaves Skip and Up Next fully responsive", async () => {
  enable();
  const meta = { ...movie, id: "tt808", type: "series", videos: [1, 2].map(episode => ({
    id: "tt808:1:" + episode, season: 1, episode,
    contentAdvisories: [{ category: episode === 1 ? "Substances" : "Frightening scenes", severity: "Mild" }],
  })) };
  await open(meta);
  press(action("open-episode"));
  await settle();
  await play();
  assert.match(notice().textContent, /Substances · Mild/);
  assert.doesNotMatch(notice().textContent, /Violence|Frightening/);
  player.setSkipSegments(player.currentPlayToken(), [{ kind: "intro", start: 30, end: 90 }]);
  video().currentTime = 35;
  fire(video(), "timeupdate");
  assert.equal(host.querySelector("#pl-skipseg").hidden, false);
  press(host.querySelector("#pl-skipseg"));
  assert.equal(video().currentTime, 90);
  assert.ok(notice());
  video().currentTime = 1799;
  fire(video(), "timeupdate");
  assert.equal(host.querySelector("#up-next").hidden, false);
  assert.equal(host.querySelector("#up-next-play").disabled, false);
  assert.equal(host.querySelector("#up-next-stay").disabled, false);
  assert.equal(host.querySelector("#pl-next").hidden, true, "avoid a duplicate Next control");
  controllerNavigate("back");
  assert.equal(host.querySelector("#up-next").hidden, true, "Back cancels Up Next first");
  assert.equal(host.querySelector("#pl-next").hidden, false);
  assert.ok(notice());
  controllerNavigate("back");
  assert.equal(notice(), null);
  assert.ok(video());
});

test("a contradictory content ID never supplies advisories to this title", async () => {
  enable();
  await open({ ...movie, contentAdvisories: [
    { titleId: "tt723", category: "Violence", severity: "Moderate" },
    { episodeId: "tt722:1:1", category: "Language", severity: "Severe" },
  ] });
  assert.match(panel().textContent, /Unavailable/);
  assert.doesNotMatch(panel().textContent, /Violence|Language/);
});

test("an oversized link list cannot expose a category marked as a spoiler beyond the limit", async () => {
  enable();
  const row = { category: "Language", severity: "Mild" };
  const link = { category: "Content advisory", name: "Language: Mild", spoiler: true };
  const links = Array.from({ length: 255 }, () => ({ category: "Other", name: "Fixture" }));
  await open({ ...movie, contentAdvisories: [row], links: [...links, link] });
  assert.doesNotMatch(panel().textContent, /Language|Mild/);
  assert.ok(action("advisory-reveal"));
  await open({ ...movie, contentAdvisories: [row], links: [...links, links[0], link] });
  assert.doesNotMatch(panel().textContent, /Language|Mild/);
  assert.match(panel().textContent, /Unavailable/);
  await play();
  assert.match(notice().textContent, /Unavailable/);
  assert.doesNotMatch(notice().textContent, /Language|Mild/);
});

test("a retired advisory section cannot return through pinned layout, editor or search", async () => {
  const { viewerLocal } = await import("./viewerLocal.ts");
  const layout = viewerLocal("settings-order").key;
  for (const pinned of ["history", "advisories"]) {
    localStorage.setItem(profilesKey, JSON.stringify(roster));
    storage(profilesKey);
    for (const [key] of keys()) localStorage.removeItem(key);
    localStorage.setItem(layout, JSON.stringify({ order: [], pinned: [pinned], hidden: [] }));
    enable();
    const input = settings.querySelector("#settings-search");
    const search = words => {
      input.value = words;
      input.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    };
    press(settings.querySelector("[data-section-editor-toggle]"));
    assert.ok(settings.querySelector('[data-section-id="advisories"]'));
    const stale = action("toggle-advisories");
    localStorage.setItem(profilesKey, JSON.stringify([{ ...normal, kids: true }]));
    storage(profilesKey);
    assert.ok(!action("toggle-advisories"));
    assert.ok(!settings.querySelector('[data-section-id="advisories"]'));
    search("content advisories");
    assert.ok(!action("toggle-advisories"));
    assert.ok(settings.querySelector("[data-settings-go]").disabled);
    assert.match(settings.querySelector("[data-settings-status]").textContent, /No settings found/);
    search("playback");
    assert.ok(!settings.querySelector("[data-settings-go]").disabled);
    search("");
    stale.click();
    assert.ok(!action("toggle-advisories"));
    disposeSettingsHistory();
    settings.textContent = "";
  }
  localStorage.removeItem(layout);
});

test("desktop waits for advancing session-bound playback before showing a resumed advisory", async () => {
  enable();
  const { detailAdvisories } = await import("../views/contentAdvisories.ts");
  const guide = detailAdvisories(movie, () => true);
  await native.playNative({ infoHash: "a".repeat(40) }, "Synthetic",
    { item: movie, startSeconds: 120, advisory: guide.start(null) });
  const sample = positionMs => ({ positionMs, durationMs: 200000 });
  f.progress(sample(110000), false);
  for (const position of [120000, 120000, 118000]) {
    f.progress(sample(position), true);
    assert.ok(!notice());
  }
  f.progress(sample(119000), true);
  assert.ok(notice());
  guide.retire();
});

test("direct and hinted schedule spellings suppress movie guides on titles and stream notices", async () => {
  enable();
  for (const key of ["is_live", "has_scheduled_videos", "is_scheduled"]) {
    await open({ ...movie, [key]: true });
    assert.ok(!panel(), key);
    f.streams = [{ url: "https://media.invalid/movie", name: "1080p English", behaviorHints: { [key]: true } }];
    await open();
    await play();
    assert.ok(!notice(), key);
    player.close();
  }
});
