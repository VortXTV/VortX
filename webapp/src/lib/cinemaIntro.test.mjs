import test, { beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { setMaxListeners } from "node:events";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Real viewer, settings, route, Detail, ranking, TV navigation and desktop file checks.
// The film sinks, transport and preview element only record synthetic selections.
const f = globalThis.cinemaFixture = {};
const player = `const f=globalThis.cinemaFixture;
  export const play=async (url,title,options)=>{ f.plays.push({url,options,launcher:document.activeElement}); f.token++; f.open=true; },
    currentPlayToken=()=>f.token,isPlayerOpen=()=>f.open,close=()=>{ f.token++; f.open=false; },
    dismissPlayerSurface=()=>false,setSkipSegments=()=>{};`;
const mocks = {
  "../lib/player": player,
  "../lib/nativePlayer": `export const playNative=async (file,title,options)=>globalThis.cinemaFixture.native.push({file,options}),
    releaseNative=()=>{};`,
  "../lib/store": `export * from "${new URL("./store.ts", import.meta.url)}";
    export const cwPosition=()=>globalThis.cinemaFixture.resume;`,
  "../lib/addon": `const f=globalThis.cinemaFixture;
    export const fetchMeta=async()=>f.meta,fetchSimilar=async()=>[],fetchSubtitles=async()=>[],
      fetchStreams=async a=>{f.lookups++; return [{transportUrl:a[0].transportUrl,addonName:"Fixture",streams:f.rows}];};`,
  "../lib/skip": "export const fetchSkipSegments=async()=>[];",
  "../lib/trailer": `export const resolveBackendTrailer=async()=>globalThis.cinemaFixture.trailer,userTrailerLang=()=>"en";`,
  "../lib/account": "export const currentSession=()=>null,accountSyncStatus=()=>({}),signOut=()=>{},retryAccountSync=()=>{};",
  "../lib/controllerInput": "export const connectedControllerFamily=()=>null;",
  "./board": "export const posterCard=()=>'';",
};
registerHooks({ resolve(specifier, context, next) {
  let code = /views\/(settings|detail)\.ts$/.test(context.parentURL) && mocks[specifier];
  if (context.parentURL?.endsWith("/lib/tvnav.ts") && specifier === "./player") code = player;
  return code ? { url: "data:text/javascript," + encodeURIComponent(code), shortCircuit: true } : next(specifier, context);
} });
const timers = new Map();
let timer = 0;
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout(fn, ms) { timers.set(++timer, { fn, ms }); return timer; },
  clearTimeout(id) { timers.delete(id); },
});
setMaxListeners(48, window);
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement, createElement: tag => {
  if (tag === "video") return Object.assign(Object.defineProperty(new dom.FakeElement(tag), "src", {
    set(url) { this.setAttribute("src", url); }, get() { return this.getAttribute("src"); },
  }), {
    play() { f.previews.push(this); return f.reject ? Promise.reject(Error("blocked")) : Promise.resolve(); },
    pause() { this.paused = true; }, load() { this.loaded = true; },
  });
} });
globalThis.document = dom.document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.location = { search: "", origin: "https://web.vortx.tv", href: "https://example.invalid/" };
globalThis.history = { replaceState(_state, _title, url) { location.hash = url; } };
globalThis.MutationObserver = class { observe() {} disconnect() {} };
globalThis.requestAnimationFrame = () => 1;
globalThis.getComputedStyle = () => ({ visibility: "visible" });
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
const hash = "a".repeat(40);
globalThis.fetch = async url => {
  if (url === "http://127.0.0.1:54321/" + hash + "/create" && f.shell) {
    f.checks++;
    const result = Response.json({ infoHash: hash, files: [{ name: "Film.1080p.mp4", length: 1234 }] });
    Object.defineProperty(result, "url", { value: url });
    return result;
  }
  f.outbound++;
  throw Error("Unexpected request");
};
const provider = "https://provider.invalid/manifest.json";
const addon = { transportUrl: provider, manifest: { id: "fixture", name: "Fixture", resources: ["stream"] } };
const film = { type: "movie", id: "tt1234567", name: "Synthetic film", releaseInfo: "2023", runtime: "98 min",
  imdbRating: "8.2", certification: "PG-13", description: "Never show me",
  contentAdvisories: [{ category: "Violence", severity: "Mild" }, { category: "Language", severity: "Severe", spoiler: true }] };
const viewer = { id: "viewer", name: "Viewer", avatar: "V", look: {} };
const profiles = "vortx.web.profiles.v1", active = "vortx.web.activeProfile.v1", addons = "vortx.web.addons.v1";
const setup = () => {
  localStorage.setItem(profiles, JSON.stringify([viewer, { ...viewer, id: "second" }]));
  localStorage.setItem(active, viewer.id);
  localStorage.setItem(addons, JSON.stringify([provider]));
};
setup();
(await import("./vault.ts")).startSessionAuthority();
const { renderSettings, handleSettingsClick, disposeSettingsHistory } = await import("../views/settings.ts");
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { controllerNavigate, initTvPlatform } = await import("./tvnav.ts");
const { backendTrailerUrl } = await import("./trailer.ts");
const { exportBackup } = await import("./store.ts");
const { primeTorrentServer } = await import("./desktop.ts");
const { updateSettings } = await import("./settings.ts");
const add = (parent, id) => {
  const el = parent.appendChild(document.createElement("div"));
  el.id = id;
  return el;
};
const app = add(document.body, "app"), main = add(app, "main"), detail = add(app, "detail-host");
detail.className = "active";
main.addEventListener("click", event => handleSettingsClick(event.target));
detail.addEventListener("click", event => { void handleDetailClick(event.target); });
const settle = () => new Promise(resolve => setImmediate(resolve));
const action = name => app.querySelector('[data-action="' + name + '"]');
const intro = () => document.getElementById("cinema-intro");
const control = name => intro()?.querySelector('[data-cinema="' + name + '"]');
const press = node => { assert.ok(node, "control exists"); node.focus(); node.click(); };
const watch = () => press(action("play-best"));
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));
const saved = () => [...localStorage.values].filter(([key]) => key.includes("cinema-intro"));
const alarm = (ms = 5000) => {
  const entry = [...timers].find(([, t]) => t.ms === ms);
  assert.ok(entry, "bounded timer of " + ms + " ms");
  return () => { timers.delete(entry[0]); entry[1].fn(); };
};
const enable = () => {
  renderSettings(main);
  assert.equal(action("toggle-cinema-intro")?.getAttribute("aria-checked"), "false", "starts off");
  press(action("toggle-cinema-intro"));
  assert.equal(action("toggle-cinema-intro")?.getAttribute("aria-checked"), "true");
};
async function open(meta = film, route = "#/detail/" + meta.type + "/" + meta.id) {
  f.meta = meta;
  location.hash = route;
  await openDetail(detail, [addon], meta.type, meta.id);
  await settle();
}
beforeEach(() => {
  Object.assign(f, { token: 0, resume: 0, checks: 0, outbound: 0, lookups: 0, plays: [], previews: [], native: [],
    shell: false, open: false, reject: false, trailer: null, rows: [{ url: "https://media.invalid/film.mp4", name: "1080p English" }] });
  for (const key of localStorage.values.keys()) if (/cinema-intro|advisories/.test(key)) localStorage.removeItem(key);
  setup();
  timers.clear();
  document.hidden = false;
  document.pictureInPictureElement = null;
});
afterEach(() => {
  localStorage.fault = undefined;
  delete globalThis.__TAURI__;
  closeDetail();
  disposeSettingsHistory();
  main.textContent = detail.textContent = "";
  document.activeElement = document.body;
  assert.equal(f.outbound, 0);
  const stale = intro();
  stale?.remove();
  const inert = app.hasAttribute("inert");
  app.removeAttribute("inert");
  assert.ok(!stale && !inert, "intro released the application");
});

test("off is synchronous, opt-in is searchable, profile-local and absent from backups", async () => {
  await open();
  watch();
  assert.equal(f.plays.length, 1);
  assert.equal(saved().length, 0);
  f.open = false;
  enable();
  assert.ok(document.activeElement === action("toggle-cinema-intro"));
  const search = main.querySelector("#settings-search");
  search.value = "preshow";
  search.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  const section = action("toggle-cinema-intro").closest(".settings-section");
  assert.ok(!section.hidden);
  assert.match(section.textContent, /This profile on this browser/);
  assert.equal(action("cinema-trailer").getAttribute("aria-checked"), "false");
  assert.equal(saved().length, 1);
  assert.doesNotMatch(saved()[0][1], /Synthetic|tt1234567|viewer|https|\.mp4/);
  assert.doesNotMatch(exportBackup(), /cinema-intro|cinemaIntro/);
  const stale = action("toggle-cinema-intro");
  localStorage.setItem(active, "second");
  storage(active);
  assert.ok(!action("toggle-cinema-intro"));
  stale.click();
  renderSettings(main);
  assert.equal(action("toggle-cinema-intro").getAttribute("aria-checked"), "false");
  assert.equal(saved().length, 1);
});

test("Skip stays in the same gesture, takes the original top row once and never looks up more sources", async () => {
  enable();
  const before = saved();
  await open();
  const button = action("play-best");
  watch();
  assert.equal(f.plays.length, 0);
  assert.equal(intro().getAttribute("role"), "dialog");
  assert.equal(intro().getAttribute("aria-modal"), "true");
  assert.ok(intro().querySelector('[role="status"]'));
  assert.ok(app.hasAttribute("inert"));
  const skip = control("skip"), next = alarm();
  assert.ok(document.activeElement === skip);
  assert.match(intro().textContent, /PG-13/);
  assert.doesNotMatch(intro().innerHTML, /Never show me|Violence|Severe|https/);
  button.click();
  assert.ok(control("skip") === skip);
  skip.click();
  assert.equal(f.plays.length, 1, "no await before play");
  skip.click();
  next();
  assert.ok(!intro());
  assert.equal(f.plays.length, 1);
  assert.equal(f.plays[0].launcher === action("play-best"), true, "the player can restore its launcher");
  assert.equal(f.plays[0].url, f.rows[0].url);
  assert.equal(f.plays[0].options.viewerSelectedSource, false);
  assert.equal(f.lookups, 1);
  assert.deepEqual(saved(), before);
});

for (const parameter of ["exp=1800000002", "expires=1800000002000", "expire=1800000002",
    "EXPIRY=1800000002000", "expires=1900000000&exp=1800000002",
    "X-Amz-Date=20270115T080000Z&X-Amz-Expires=2", "x-goog-date=20270115T080000Z&x-goog-expires=2"]) {
  test("delayed Watch returns to Refresh after " + parameter, async t => {
    let now = 1_800_000_000_000;
    t.mock.method(Date, "now", () => now);
    enable();
    f.rows[0].url = "https://media.invalid/file.mp4?" + parameter;
    await open();
    watch();
    assert.ok(intro());
    now += 3000;
    press(control("skip"));
    assert.equal(f.plays.length, 0);
    assert.equal(f.lookups, 1);
    assert.ok(document.activeElement === action("refresh-sources"));
    watch();
    assert.ok(!intro());
    assert.equal(f.plays.length, 0);
  });
}

test("two bounded cards and only the expressly enabled, nonspoiler advisory", async () => {
  enable();
  press(action("toggle-advisories"));
  await open();
  watch();
  assert.match(intro().textContent, /Violence · Mild/);
  assert.match(intro().textContent, /IMDb.*8.2/);
  assert.doesNotMatch(intro().textContent, /Language|Severe/);
  const skip = control("skip");
  alarm()();
  assert.match(intro().textContent, /2023/);
  assert.match(intro().textContent, /98 min/);
  assert.ok(document.activeElement === skip);
  assert.equal(f.plays.length, 0);
  alarm()();
  assert.equal(f.plays.length, 1);
  assert.ok(!intro());
});

test("invalid or disabled inputs add zero delay and cannot inject an address or free text", async () => {
  enable();
  await open({ ...film, imdbRating: "8.2 <img>", releaseInfo: "2020: click", runtime: "89 mins https://x.invalid",
    certification: "R<script>", ageRating: 100, trailerStreams: [{ url: "https://media.invalid/preview" }] });
  watch();
  assert.ok(!intro());
  assert.equal(f.plays.length, 1);
  f.open = false;
  press(action("cinema-ratings"));
  press(action("cinema-facts"));
  await open();
  watch();
  assert.ok(!intro());
  assert.equal(f.plays.length, 2);
});

test("private, Resume, watch links, live flags, source rows and episodes start immediately", async () => {
  enable();
  const direct = () => {
    const n = f.plays.length;
    watch();
    assert.equal(f.plays.length, n + 1);
    assert.ok(!intro());
    f.open = false;
  };
  await open();
  press(action("private-playback"));
  direct();
  assert.equal(f.plays.at(-1).options.privatePlayback, true);
  f.resume = 8;
  await open(); direct();
  f.resume = 0;
  await open(film, "#/watch/movie/tt1234567?play=1"); direct();
  await open(film, "#/watch/movie/tt1234567"); direct();
  await open({ ...film, behaviorHints: { isLive: true } }); direct();
  await open();
  press(action("toggle-sources"));
  const n = f.plays.length;
  press(action("play-stream"));
  assert.equal(f.plays.length, n + 1);
  assert.ok(!intro());
  f.open = false;
  const episode = { ...film, type: "series", videos: [{ id: film.id + ":1:1", season: 1, episode: 1 }] };
  await open(episode);
  await handleDetailClick(action("open-episode"));
  await settle();
  direct();
});

test("an episode, scheduled video or unknown inventory cannot trigger a film intro", async () => {
  enable();
  const inventories = [[{ id: film.id + ":1:1", season: 1, episode: 1 }], [{ id: film.id, isLive: true }], [{}], ["unknown"]];
  for (const videos of inventories) {
    await open({ ...film, videos });
    watch();
    assert.ok(!intro());
    f.open = false;
  }
  assert.equal(f.plays.length, inventories.length);
});

test("a contradictory certificate, another title’s link and an unlabelled runtime are omitted", async () => {
  enable();
  const title = { ...film, runtime: "144", releaseInfo: "", certification: undefined, imdbRating: "",
    links: [{ category: "certificate", name: "PG", titleId: "different" }] };
  for (const meta of [title, { ...title, links: [], certification: "R", mpaa: "PG" }]) {
    await open(meta);
    watch();
    assert.ok(!intro());
    f.open = false;
  }
  assert.equal(f.plays.length, 2);
});

test("Details only and hidden categories stay off the pre-show, even after a spoiler reveal", async () => {
  enable();
  press(action("toggle-advisories"));
  press(main.querySelector('[data-action="advisory-seconds"][data-seconds="0"]'));
  await open();
  press(action("advisory-reveal"));
  watch();
  assert.doesNotMatch(intro().textContent, /Language|Violence/);
  press(control("cancel"));
  press(main.querySelector('[data-action="advisory-seconds"][data-seconds="5"]'));
  press(main.querySelector('[data-action="advisory-category"][data-category="violence"]'));
  await open();
  watch();
  assert.doesNotMatch(intro().textContent, /Language|Violence/);
});

test("an interrupted device cannot start an old film when a late timer wakes up", async () => {
  enable();
  press(action("cinema-facts"));
  await open();
  watch();
  const now = Date.now;
  try {
    const wake = now() + 60000;
    Date.now = () => wake;
    alarm()();
  } finally { Date.now = now; }
  assert.equal(f.plays.length, 0);
  assert.ok(!intro());
});

test("a suspended preview drops its media on Back even when media cleanup is unavailable", async () => {
  enable();
  press(action("cinema-trailer"));
  f.trailer = backendTrailerUrl(film.id, film.type, "en");
  await open();
  watch();
  press(control("trailer"));
  const [video] = f.previews;
  video.load = () => { throw Error("not supported"); };
  press(control("cancel"));
  assert.ok(!intro());
  assert.equal(f.plays.length, 0);
  assert.equal(app.hasAttribute("inert"), false);
});

test("ordinary keyboard Escape, Tab and delayed delivery never dispatch stale playback", async () => {
  enable();
  await open();
  watch();
  const next = alarm();
  const skip = control("skip"), cancel = control("cancel");
  skip.dispatchEvent(keydown("Tab", { shiftKey: true }));
  assert.ok(document.activeElement === cancel);
  cancel.dispatchEvent(keydown("Tab"));
  assert.ok(document.activeElement === skip);
  const escape = keydown("Escape");
  skip.dispatchEvent(escape);
  assert.equal(escape.defaultPrevented, true);
  assert.ok(document.activeElement === action("play-best"));
  assert.ok(!intro());
  next();
  skip.click();
  assert.equal(f.plays.length, 0);
});

for (const [name, change] of [
  ["route", () => { location.hash = "#/detail/movie/other"; }],
  ["history", () => window.dispatchEvent(new Event("popstate"))],
  ["same title reopened", () => open()],
  ["another player", () => f.token++],
  ["picture in picture", () => { document.pictureInPictureElement = {}; }],
  ["resume arrived", () => { f.resume = 8; }],
  ["provider revoked", () => localStorage.setItem(addons, "[]")],
  ["release substituted", () => { f.rows[0].url = "https://media.invalid/other"; }],
  ["player setting changed", () => updateSettings({ preferredQuality: 720 })],
  ["preferences removed", () => { const key = saved()[0][0]; localStorage.removeItem(key); storage(key); }],
  ["profile switch", () => { localStorage.setItem(active, "second"); storage(active); }],
  ["background", () => { document.hidden = true; document.dispatchEvent(new FakeEvent("visibilitychange")); }],
  ["pagehide", () => window.dispatchEvent(new Event("pagehide"))],
  ["new protection", () => { f.rows[0].drm = true; }],
  ["window blur", () => window.dispatchEvent(new Event("blur"))],
  ["new schedule marker", () => { f.rows[0].isLive = true; }],
  ["close", () => closeDetail()],
]) test("revokes both buttons and timeouts on " + name, async () => {
  enable();
  await open();
  watch();
  const skip = control("skip"), next = alarm();
  await change();
  skip.click();
  next();
  assert.ok(!intro());
  assert.equal(f.plays.length, 0);
});

test("Kids, restricted and unknown parental policies never get the control", () => {
  for (const flags of [{ kids: true }, { restricted: true }, { parental: { maturityCeiling: 12 } }]) {
    localStorage.setItem(profiles, JSON.stringify([{ ...viewer, ...flags }]));
    storage(profiles);
    renderSettings(main);
    assert.ok(!action("toggle-cinema-intro"));
  }
});

test("failed writes, unreadable records and future keys cannot silently enable the intro", async () => {
  renderSettings(main);
  localStorage.fault = (op, key) => { if (op === "before-set" && key.includes("cinema-intro")) throw Error("quota"); };
  press(action("toggle-cinema-intro"));
  assert.match(main.querySelector("[data-cinema-error]").textContent, /could not save/i);
  assert.equal(saved().length, 0);
  localStorage.fault = undefined;
  enable();
  const [key, value] = saved()[0];
  for (const damaged of ["{invalid", JSON.stringify({ ...JSON.parse(value), other: true })]) {
    localStorage.setItem(key, damaged);
    await open();
    f.open = false;
    watch();
    assert.ok(!intro());
    assert.equal(localStorage.getItem(key), damaged);
  }
  assert.equal(f.plays.length, 2);
});

test("trailer requires a separate switch, a matching resolved backend link and a deliberate press", async () => {
  enable();
  f.trailer = backendTrailerUrl(film.id, film.type, "en");
  await open();
  watch();
  assert.ok(!control("trailer"));
  press(control("cancel"));
  press(action("cinema-trailer"));
  f.trailer = "https://media.invalid/preview.mp4";
  await open();
  watch();
  assert.ok(!control("trailer"));
  press(control("cancel"));
  f.trailer = backendTrailerUrl(film.id, film.type, "en");
  await open();
  watch();
  assert.equal(f.previews.length, 0);
  const previous = alarm();
  const offer = control("trailer");
  press(offer);
  offer.click();
  previous();
  assert.equal(f.previews.length, 1);
  const [video] = f.previews;
  assert.equal(video.src, f.trailer);
  assert.equal(video.muted, true);
  assert.ok(document.activeElement === control("skip"));
  assert.equal(f.plays.length, 0);
  const expiry = alarm(15000);
  press(control("skip"));
  assert.ok(video.paused && !video.src && video.loaded);
  expiry();
  video.dispatchEvent(new FakeEvent("ended"));
  assert.equal(f.plays.length, 1);
});

for (const end of ["cancel", "error", "ended", "blocked", "deadline"]) test("trailer only, " + end, async () => {
  enable();
  for (const feature of ["cinema-ratings", "cinema-facts", "cinema-trailer"]) press(action(feature));
  await open();
  watch();
  assert.equal(f.plays.length, 1, "no eligible media");
  f.open = false;
  f.trailer = backendTrailerUrl(film.id, film.type, "en");
  await open();
  watch();
  assert.ok(intro());
  f.reject = end === "blocked";
  press(control("trailer"));
  const [video] = f.previews;
  if (end === "cancel") press(control("cancel"));
  else if (end === "deadline") alarm(15000)();
  else if (end !== "blocked") video.dispatchEvent(new FakeEvent(end));
  await settle();
  assert.ok(video.paused && !video.src);
  assert.equal(f.plays.length, end === "cancel" ? 1 : 2);
  assert.ok(!intro());
});

async function desktop() {
  f.shell = true;
  globalThis.__TAURI__ = { core: { invoke: async cmd => cmd === "server_base_url" ? "http://127.0.0.1:54321" : null } };
  assert.equal(await primeTorrentServer(), true);
  f.rows = [{ infoHash: hash, fileIdx: 0, name: "1080p" }];
}
test("desktop movie checks wait until Skip, retain the exact file and still run only once", async () => {
  await desktop();
  enable();
  await open();
  watch();
  assert.equal(f.checks, 0);
  press(control("cancel"));
  assert.equal(f.checks, 0);
  watch();
  const skip = control("skip");
  skip.click();
  skip.click();
  await settle();
  assert.equal(f.checks, 1);
  assert.equal(f.native.length, 1);
  assert.equal(f.native[0].file.infoHash, hash);
  assert.equal(f.native[0].options.checkedFile.index, 0);
});

test("a replaced desktop bridge cannot inherit a pending movie", async () => {
  await desktop();
  enable();
  await open();
  watch();
  const stale = control("skip");
  await desktop();
  stale.click();
  assert.ok(!intro());
  assert.equal(f.checks, 0);
});

test("TV remotes and game controllers stay inside the overlay, Back cancels, held OK cannot submit", async () => {
  location.search = "?tv=1";
  initTvPlatform();
  enable();
  await open();
  for (const back of [461, 10009, "controller"]) {
    watch();
    const skip = control("skip"), cancel = control("cancel");
    skip.getBoundingClientRect = () => ({ left: 0, top: 0, width: 100, height: 40 });
    cancel.getBoundingClientRect = () => ({ left: 130, top: 0, width: 100, height: 40 });
    skip.dispatchEvent(keydown("Enter", { repeat: true }));
    assert.ok(intro());
    skip.dispatchEvent(keydown("ArrowRight"));
    assert.ok(document.activeElement === cancel);
    if (back === "controller") assert.ok(controllerNavigate("back"));
    else cancel.dispatchEvent(keydown("Unidentified", { keyCode: back }));
    assert.ok(!intro());
    assert.ok(document.activeElement === action("play-best"));
    assert.equal(location.hash, "#/detail/movie/tt1234567");
    assert.equal(f.plays.length, 0);
  }
  watch();
  control("skip").dispatchEvent(keydown("Enter"));
  assert.equal(f.plays.length, 1);
});
