import test from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Exercise the real settings and detail views. The player and add-on boundary stay offline.
const badges = new URL("./sourceBadges.ts", import.meta.url).href;
const mocks = {
  "../lib/sourceBadges": `export * from "${badges}";
    import { badgePainter as original } from "${badges}";
    export function badgePainter(...args) { globalThis.beforePalette?.(); return original(...args); }`,
  "../lib/addon": 'export const supportsResource=()=>false, fetchMeta=async()=>globalThis.seriesFixture??{type:"movie",id:"fixture",name:"Film"}, fetchStreams=async()=>globalThis.groups, fetchSubtitles=async()=>[], fetchSimilar=async()=>[];',
  "../lib/player": 'export const play=async(url,title,options)=>{globalThis.plays++;globalThis.lastPlay={url,options}}, close=()=>{globalThis.playing=false},isPlayerOpen=()=>globalThis.playing,currentPlayToken=()=>0,setSkipSegments=()=>{};',
  "../lib/nativePlayer": 'export const playNative=async()=>{},releaseNative=()=>{};',
  "../lib/trailer": 'export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>"en",backendTrailerVideoUrl=()=>null;',
  "../lib/skip": 'export const fetchSkipSegments=async()=>[];',
  "../lib/account": 'export const currentSession=()=>null,signOut=()=>{},accountSyncStatus=()=>({}),retryAccountSync=()=>{};',
  "../lib/vault": 'export const sessionOwner=()=>({}),onSessionAuthority=()=>()=>{};',
  "../lib/controllerInput": 'export const connectedControllerFamily=()=>null;',
  "./board": 'export const posterCard=()=>"";',
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/tvnav.ts") && ["./player","./playerControls"].includes(specifier)) {
    const stub = "export const isPlayerOpen=()=>false,dismissPlayerSurface=()=>false,close=()=>{},hidePlayerControls=()=>false;";
    return {url:"data:text/javascript," + encodeURIComponent(stub), shortCircuit:true};
  }
  if (context.parentURL?.includes("/views/") && mocks[specifier]) {
    return {url:"data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit:true};
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(url)) return {url:url.href, shortCircuit:true};
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class {};
const dom = createFakeDom({Base:HTMLElement});
globalThis.document = dom.document;
document.querySelector = selector => document.body.querySelector(selector);
document.documentElement.style = { setProperty() {}, removeProperty() {} };
globalThis.HTMLDialogElement = dom.FakeElement;
dom.FakeElement.prototype.showModal = function () { this.setAttribute("open",""); };
dom.FakeElement.prototype.close = function () { this.removeAttribute("open"); };
globalThis.window = new EventTarget();
globalThis.location = {href:"https://web.invalid/#/detail"};
globalThis.history = {
  state:null,
  pushState(v) { this.state = v; },
  back() { this.state = null; window.dispatchEvent(new Event("popstate")); },
};
const store = new Map();
globalThis.sessionStorage = {getItem:()=>null};
globalThis.localStorage = {getItem:k=>store.get(k) ?? null, setItem:(k,v)=>store.set(k,String(v)), removeItem:k=>store.delete(k)};
globalThis.plays = 0;
globalThis.groups = [{transportUrl:"synthetic",addonName:"Lamp",streams:[
  {url:"https://media.invalid/a",name:"Episode 4K DV HEVC",description:"WEB-DL 18.4 GB"},
  {url:"https://media.invalid/b",name:"Episode 1080p CAM"},
]}];
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { renderSettings, handleSettingsClick } = await import("../views/settings.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const { STYLE, SEEN, TINTS, BADGE_DEFAULTS } = await import("./sourceBadgeSettings.ts");
const { activeProfile, addProfile, deleteProfile } = await import("./profiles.ts");
const host = document.createElement("div");
document.body.appendChild(host);
const toggle = () => handleDetailClick(host.querySelector('[data-action="toggle-sources"]'));
const chooser = () => document.getElementById("source-badge-chooser");
const sourceIds = () => host.querySelectorAll(".stream").map(node => [node.dataset.base,node.dataset.index]);
const open = async () => { await openDetail(host, [], "movie", "fixture"); await new Promise(resolve => setImmediate(resolve)); };

test("choosing Tinted on real rows preserves order and identity and never plays or shows twice", async () => {
  await open();
  assert.equal(chooser(),null);
  await toggle();
  const before = sourceIds();
  assert.equal(before.length,2);
  assert.equal(host.querySelector(".source-badge"),null);
  assert.ok(chooser());
  chooser().querySelector('[data-choice="tinted"]').click();
  assert.equal(getSettings()[STYLE],"tinted");
  assert.equal(getSettings()[SEEN],true);
  assert.deepEqual(sourceIds(),before);
  assert.ok(host.querySelector('[data-badge="quality.4k"]'));
  assert.ok(host.querySelector('[data-badge="warning.cam"]'));
  assert.match(host.querySelector(".stream").getAttribute("aria-label"), /4K Ultra HD.*Dolby Vision/);
  await toggle(); await toggle();
  assert.equal(chooser(),null);
  assert.equal(plays,0);
  closeDetail();
});

// Drive real source rows and Enter, with a manually stepped browser clock. Only the optional
// palette is stalled. A measured delay never decides the pass, the order at the play sink does.
async function withBadgeFrames(run) {
  const previous = groups, settings = getSettings(), count = plays;
  const jobs = new Map();
  let next = 0;
  window.requestAnimationFrame = job => { jobs.set(++next,job); return next; };
  window.cancelAnimationFrame = id => jobs.delete(id);
  const frame = () => {
    const batch = [...jobs.values()];
    jobs.clear();
    for (const job of batch) job(performance.now());
  };
  const drain = () => { for (let i = 0; jobs.size && i < 80; ++i) frame(); assert.equal(jobs.size,0); };
  const select = event => { void handleDetailClick(event.target); };
  host.addEventListener("click",select);
  const enter = (button, repeat = false) => {
    button.focus();
    if (button.dispatchEvent(keydown("Enter",{ repeat }))) button.click();
  };
  try {
    updateSettings({ [STYLE]:"tinted", [SEEN]:true, useAddonOrder:true, limitPerAddon:false });
    await run({ jobs, frame, drain, enter });
  } finally {
    closeDetail();
    host.removeEventListener("click",select);
    delete window.requestAnimationFrame;
    delete window.cancelAnimationFrame;
    delete globalThis.beforePalette;
    globalThis.groups = previous;
    globalThis.plays = count;
    delete globalThis.lastPlay;
    updateSettings(settings);
  }
}

test("stalled optional badges never delay the first playable source or steal focus", async () => {
  await withBadgeFrames(async ({ jobs, frame, drain, enter }) => {
    const streams = Array.from({length:40}, (_,i) => ({
      url:"https://media.invalid/" + i + ".mp4", name:"Episode 4K DV HEVC " + i, description:"WEB-DL 18.4 GB"
    }));
    globalThis.groups = [{...groups[0],streams}];
    const waits = [], observed = [];
    const sleeper = new Int32Array(new SharedArrayBuffer(4));
    for (let i = 0; i < 5; ++i) {
      await open();
      let painted = 0;
      globalThis.beforePalette = () => { ++painted; Atomics.wait(sleeper,0,0,60); };
      const before = plays, start = performance.now();
      await toggle();
      const rows = host.querySelectorAll(".stream");
      assert.equal(rows.length,40);
      const button = rows[0], initial = button.getAttribute("aria-label");
      enter(button,true);
      assert.equal(plays,before,"held Enter must not play");
      enter(button);
      waits.push(Number((performance.now() - start).toFixed(2)));
      assert.equal(plays,before+1);
      assert.equal(lastPlay.url,streams[Number(button.dataset.index)].url);
      observed.push(painted);
      assert.ok(jobs.size <= 1,"one frame callback for the whole page");
      frame();
      assert.equal(painted,observed[i],"allow an initial browser paint before decorating");
      drain();
      assert.equal(painted,1);
      assert.ok(button.querySelector('[data-badge="quality.4k"]'));
      assert.match(initial,/4K/);
      assert.match(button.getAttribute("aria-label"),/4K Ultra HD.*Dolby Vision/);
      assert.equal(document.activeElement,button);
      assert.equal(host.querySelector(".stream"),button);
      assert.equal(plays,before+1);
      closeDetail();
    }
    console.log("40 rows, 60 ms palette stall, open-to-Enter sink ms",waits,"palettes before Play",observed);
    assert.deepEqual(observed,[0,0,0,0,0]);
  });
});

test("a late badge pass cannot decorate or select a replacement after source search, close or a profile change", async () => {
  await withBadgeFrames(async ({jobs, frame, drain, enter}) => {
    let calls = 0;
    globalThis.beforePalette = () => { ++calls; };
    await open(); await toggle();
    const retired = host.querySelector(".stream");
    retired.focus();
    frame();
    const stale = [...jobs.values()];
    assert.equal(stale.length,1);
    const field = host.querySelector(".source-query");
    field.focus(); field.value = "CAM";
    field.dispatchEvent(new FakeEvent("input"));
    const surviving = host.querySelector(".stream");
    assert.notEqual(retired,surviving);
    const before = plays;
    await handleDetailClick(retired);
    assert.equal(plays,before);
    for (const job of stale) job(performance.now());
    assert.equal(calls,0);
    assert.equal(document.activeElement,field);
    assert.equal(surviving.querySelector(".source-badge"), null);
    surviving.focus(); drain();
    assert.equal(document.activeElement,surviving);
    assert.equal(host.querySelector(".stream"),surviving);
    assert.ok(surviving.querySelector('[data-badge="warning.cam"]'));
    enter(surviving,true);
    assert.equal(plays,before);
    enter(surviving);
    assert.equal(plays,before+1);
    assert.equal(lastPlay.url,groups[0].streams[1].url);
    await open(); await toggle(); frame();
    const closed = [...jobs.values()];
    closeDetail();
    assert.equal(jobs.size,0);
    for (const job of closed) job(performance.now());
    assert.equal(calls,1);
    await open(); await toggle(); frame();
    const profile = activeProfile(), prior = profile.kids;
    try {
      profile.kids = true;
      drain();
      assert.equal(calls,1);
      assert.equal(host.querySelector(".stream"),null);
    } finally { profile.kids = prior; }
  });
});

test("refresh replaces the same slot without reviving the old source or rereading provider text", async () => {
  await withBadgeFrames(async ({jobs, frame, drain, enter}) => {
    updateSettings({[STYLE]:"plain"});
    await open(); await toggle(); frame();
    const before = plays, old = host.querySelector(".stream"), stale = [...jobs.values()];
    const stream = {url:"https://media.invalid/replaced.mp4",name:"Replacement 720p WEB-DL"};
    globalThis.groups = [{...groups[0], streams:[stream]}];
    await handleDetailClick(host.querySelector('[data-action="refresh-sources"]'));
    const current = host.querySelector(".stream");
    assert.notEqual(current,old);
    assert.equal(current.dataset.index,old.dataset.index);
    current.focus();
    for (const job of stale) job(performance.now());
    assert.equal(current.querySelector(".source-badge"),null);
    await handleDetailClick(old);
    assert.equal(plays,before);
    const name = stream.name;
    Object.defineProperty(stream,"name",{configurable:true,get(){throw new Error("provider text read again");}});
    drain();
    Object.defineProperty(stream,"name",{value:name});
    assert.equal(document.activeElement,current);
    assert.match(current.getAttribute("aria-label"),/Replacement/);
    assert.ok(current.querySelector('[data-badge="quality.720p"]'));
    enter(current,true);
    assert.equal(plays,before);
    enter(current);
    assert.equal(plays,before+1);
    assert.equal(lastPlay.url,stream.url);
  });
});

test("a redraw during palette preparation cannot paint a new page with the same row indices", async () => {
  await withBadgeFrames(async ({frame,drain}) => {
    await open(); await toggle();
    const original = host.querySelector(".stream");
    globalThis.beforePalette = () => {
      delete globalThis.beforePalette;
      void toggle(); void toggle();
    };
    frame(); frame();
    const replacement = host.querySelector(".stream");
    assert.notEqual(original,replacement);
    assert.equal(replacement.querySelector(".source-badge"),null);
    drain();
    assert.ok(replacement.querySelector('[data-badge="quality.4k"]'));
  });
});

test("optional palette failure leaves readable source buttons and keyboard activation intact", async () => {
  await withBadgeFrames(async ({drain,enter}) => {
    globalThis.beforePalette = () => { throw new Error("palette unavailable"); };
    await open(); await toggle();
    const button = host.querySelector(".stream"), before = plays;
    button.focus();
    drain();
    assert.equal(document.activeElement,button);
    assert.match(button.getAttribute("aria-label"),/4K/);
    assert.equal(button.querySelector(".source-badge"),null);
    enter(button);
    assert.equal(plays,before+1);
    assert.equal(lastPlay.url,groups[0].streams[0].url);
  });
});

test("the chooser defers for Kids, playback and other overlays, then Escape keeps Classic on this profile", async () => {
  const profile = addProfile("Friend","A");
  activeProfile().kids = true;
  await open(); await toggle();
  assert.equal(chooser(),null);
  activeProfile().kids = false;
  await toggle();
  assert.equal(host.querySelector(".stream-panel"), null, "the previous Kids list is retired");
  assert.equal(chooser(),null);
  document.pictureInPictureElement = {};
  await open(); await toggle();
  await toggle(); await toggle();
  assert.equal(chooser(),null);
  document.pictureInPictureElement = null;
  globalThis.playing = true;
  await toggle(); await toggle();
  assert.equal(chooser(),null);
  globalThis.playing = false;
  for (const layer of ["pin-prompt","profile-picker"]) {
    const overlay = document.createElement("div");
    overlay.className = layer;
    document.body.appendChild(overlay);
    await toggle(); await toggle();
    assert.equal(chooser(),null);
    overlay.remove();
  }
  assert.equal(getSettings()[SEEN],false);
  await toggle(); await toggle();
  assert.ok(chooser());
  document.activeElement.dispatchEvent(keydown("Escape"));
  assert.equal(getSettings()[STYLE],"classic");
  assert.equal(getSettings()[SEEN],true);
  closeDetail();
  deleteProfile(profile.id);
});

test("a held episode keeps focus on its sources and saves the first badge offer for a deliberate list opening", async () => {
  const previous = groups;
  globalThis.seriesFixture = { id:"tt7", type:"series", name:"Harbour", videos:[1,2].map(episode =>
    ({ id:`tt7:1:${episode}`, season:1, episode, title:`Episode ${episode}` })) };
  document.documentElement.classList.add("tv");
  updateSettings(BADGE_DEFAULTS);
  try {
    await openDetail(host, [], "series", "tt7");
    await handleDetailClick(host.querySelector('[data-action="open-episode"]'));
    await handleDetailClick(host.querySelector('[data-action="play-best"]'));
    const { url, options } = lastPlay;
    options.onSourceOutcome(url, { kind:"played", width:3840, height:2160 });
    globalThis.playing = true;
    globalThis.groups = [{ ...previous[0], streams:[{url:"https://media.invalid/next",name:"Episode 720p"}] }];
    options.onNextEpisode();
    await new Promise(resolve => setImmediate(resolve));
    assert.match(host.innerHTML,/did not start on its own/);
    const focused = document.activeElement.dataset;
    assert.equal(focused.action ?? focused.choice,"play-stream","the first source keeps TV focus");
    assert.equal(document.activeElement.dispatchEvent(keydown("Enter", { repeat: true })), false);
    assert.equal(chooser(),null);
    assert.equal(getSettings()[SEEN],false);

    await handleDetailClick(document.activeElement);
    assert.equal(lastPlay.url,"https://media.invalid/next");
    assert.equal(options.sourcePresentation(url),null,"the previous episode cannot populate the new menu");
    assert.equal(lastPlay.options.sourcePresentation(lastPlay.url)?.quality,"720p");
    assert.ok(!chooser(),"choosing a source must go straight to playback");
    assert.equal(getSettings()[SEEN],false);
    await toggle(); await toggle();
    assert.equal(document.activeElement.dataset.choice,"plain");
    document.activeElement.dispatchEvent(keydown("Escape"));
    assert.equal(getSettings()[SEEN],true);
    assert.equal(document.activeElement.dataset.action,"toggle-sources");
  } finally {
    closeDetail();
    document.documentElement.classList.remove("tv");
    globalThis.groups = previous;
    globalThis.playing = false;
    delete globalThis.seriesFixture;
    delete globalThis.lastPlay;
  }
});

test("settings repaint preserves the style choice, row previews and per-category overrides", () => {
  updateSettings(BADGE_DEFAULTS);
  renderSettings(host);
  const press = selector => assert.ok(handleSettingsClick(host.querySelector(selector)),selector);
  assert.equal(host.querySelector(".sb-options"),null);
  press('[data-style="tinted"]');
  assert.equal(getSettings()[SEEN],true);
  assert.equal(host.querySelectorAll("input[data-colour]").length,9);
  const swatch = host.querySelector('[data-category="audio"][data-tint]');
  swatch.focus();
  handleSettingsClick(swatch);
  assert.equal(JSON.parse(getSettings()[TINTS]).audio,swatch.dataset.tint);
  assert.deepEqual(document.activeElement.dataset,swatch.dataset);
  const picker = host.querySelector('[data-colour="codec"]');
  picker.value = "#cc3355";
  picker.dispatchEvent(new FakeEvent("change"));
  assert.equal(JSON.parse(getSettings()[TINTS]).codec,"#CC3355");
  press('[data-category="audio"]:not([data-tint])');
  assert.equal(getSettings()[TINTS],'{"codec":"#CC3355"}');
  press('[data-action="badge-reset"]');
  assert.equal(getSettings()[TINTS],"{}");
  press('[data-style="plain"]');
  assert.equal(host.querySelector(".sb-options"),null);
});

async function useRemote() {
  const {initTvPlatform} = await import("./tvnav.ts");
  window.webOS = {};
  globalThis.MutationObserver = class { observe() {} };
  globalThis.requestAnimationFrame = () => 0;
  host.id = "detail-host";
  host.classList.add("active");
  initTvPlatform();
}

for (const tv of [false, true]) {
  test("a held " + (tv ? "remote OK" : "desktop Enter") + " stops after a source page or focus change", async () => {
    if (tv) await useRemote();
    const previous = groups, settings = getSettings(), started = plays;
    const streams = Array.from({ length: 201 }, (_, i) => ({
      url: "https://media.invalid/" + i + ".mp4", name: "[RD+] 1080p",
      // The second expansion lands inside a closed alternatives group.
      ...(i === 79 || i === 80 ? { infoHash: "1".repeat(40), fileIdx: 0 } : {}),
    }));
    globalThis.groups = [{ ...previous[0], streams }];
    updateSettings({ [SEEN]: true, useAddonOrder: true });
    const clicked = [];
    const select = event => { clicked.push(event.target.dataset.action); void handleDetailClick(event.target); };
    host.addEventListener("click", select);
    const enter = repeat => {
      const target = document.activeElement;
      // The browser activates an uncancelled Enter. TV navigation clicks during document capture.
      if (target.dispatchEvent(keydown("Enter", { repeat })) && !tv) target.click();
    };
    const release = () => document.activeElement.dispatchEvent(new FakeEvent("keyup", { key: "Enter", bubbles: true }));
    const repeat = () => {
      const target = document.activeElement, count = clicked.length;
      enter(true);
      assert.equal(clicked.length, count, "repeat cannot press " + target.dataset.action);
      assert.equal(document.activeElement, target);
    };
    const hold = action => {
      host.querySelector('[data-action="' + action + '"]').focus();
      enter(false);
      assert.equal(clicked.at(-1), action);
      repeat();
      release();
    };
    try {
      await open(); await toggle();
      const field = host.querySelector(".source-query");
      field.value = "1080p";
      field.dispatchEvent(new FakeEvent("input"));
      hold("source-more");
      assert.equal(document.activeElement.dataset.index, "40");
      hold("source-more");
      assert.equal(document.activeElement.dataset.action, "source-alternatives");
      assert.equal(document.activeElement.getAttribute("aria-expanded"), "false");
      hold("source-alternatives");
      assert.equal(document.activeElement.getAttribute("aria-expanded"), "true");
      hold("source-more");
      hold("source-more");
      for (const action of ["source-more", "source-earlier", "source-fewer", "source-page", "source-top"]) {
        host.querySelector('[data-action="' + action + '"]:not([disabled])').focus();
        repeat();
      }
      hold("source-earlier");
      assert.equal(document.activeElement.dataset.index, "40");
      hold("source-top");
      assert.equal(document.activeElement.dataset.action, "source-sort");
      assert.equal(sourceIds().length, 160);
      hold("source-fewer");
      assert.equal(document.activeElement.dataset.index, "39");
      assert.equal(plays, started);
      enter(false);
      release();
      await new Promise(resolve => setImmediate(resolve));
      assert.equal(plays, started + 1);
      assert.equal(lastPlay.url, streams[39].url);
    } finally {
      host.removeEventListener("click", select);
      closeDetail();
      globalThis.groups = previous;
      updateSettings({ [SEEN]: settings[SEEN], useAddonOrder: settings.useAddonOrder });
    }
  });
}

test("a held remote OK cannot choose Plain or play a source on the next key repeat", async () => {
  await useRemote();
  updateSettings(BADGE_DEFAULTS);
  await open();
  let playClicks = 0;
  host.addEventListener("click", event => {
    if (event.target.dataset.action === "play-stream") playClicks++;
    else void handleDetailClick(event.target);
  });
  host.querySelector('[data-action="toggle-sources"]').focus();
  const enter = repeat => document.activeElement.dispatchEvent(keydown("Enter",{repeat}));
  enter(false);
  assert.equal(document.activeElement.dataset.choice,"plain");
  enter(true);
  assert.ok(chooser(),"opening Sources must not select the first choice on repeat");
  enter(false);
  assert.equal(chooser(),null);
  assert.equal(getSettings()[STYLE],"plain");
  enter(true);
  assert.equal(playClicks,0,"repeating the chooser press cannot also play");
  const row = host.querySelector(".stream");
  assert.ok(row,"the list stays open");
  row.focus();
  enter(false);
  assert.equal(playClicks,1,"a fresh, deliberate press still selects a source");
  closeDetail();

  const previous = globalThis.groups;
  try {
    globalThis.groups = [{ ...previous[0], streams: Array.from({ length: 6 }, (_, i) => ({
      url: "https://media.invalid/" + i, name: i === 5 ? "Uncached 720p" : "1080p",
    })) }];
    await open();
    await toggle();
    for (const action of ["source-separate", "source-limit"]) {
      host.querySelector('[data-action="' + action + '"]').focus();
      enter(false);
      enter(true);
      assert.equal(document.activeElement.dataset.action, action);
      assert.equal(document.activeElement.getAttribute("aria-pressed"), "true");
    }
    assert.equal(sourceIds().length, 4);
    enter(false);
    assert.equal(sourceIds().length, 6);
  } finally {
    closeDetail();
    globalThis.groups = previous;
  }

  updateSettings({...BADGE_DEFAULTS, hideWords:"episode"});
  try {
    await open();
    assert.equal(host.querySelector('[data-action="toggle-sources"]'),null);
    host.querySelector('[data-action="show-filtered"]').focus();
    enter(false);
    assert.equal(document.activeElement.dataset.choice,"plain");
    enter(false);
    assert.equal(chooser(),null);
    assert.equal(document.activeElement.dataset.action,"show-filtered","return to the filtered list control");
    assert.ok(host.contains(document.activeElement));
    enter(true);
    assert.equal(sourceIds().length,2,"repeating the choice must not hide the revealed rows");
    enter(false);
    assert.equal(sourceIds().length,0,"a fresh press still hides the filtered rows");
    assert.equal(playClicks,1);
  } finally {
    closeDetail();
    updateSettings({hideWords:""});
  }
});

test("the chooser uses this page's safe facts and a labelled partial example, never provider text", async () => {
  const prior = groups;
  const stream = { url:"https://private.invalid/token", name:"SECRET_NAME 720p HDR", description:"SECRET_DESC AV1" };
  globalThis.groups = [{transportUrl:"synthetic",addonName:"SECRET_ADDON",streams:[stream]}];
  updateSettings(BADGE_DEFAULTS);
  try {
    await open(); await toggle();
    const samples = chooser().querySelectorAll(".sb-sample");
    assert.equal(samples.length,4);
    for (const i of [0,2]) {
      assert.ok(samples[i].querySelector('[data-badge="quality.720p"]'));
      assert.ok(samples[i].querySelector('[data-badge="codec.av1"]'));
      assert.match(samples[i].textContent,/source list/i);
      assert.match(samples[i+1].textContent,/example.*unknown/i);
      assert.equal(samples[i+1].querySelectorAll(".source-badge").length,1);
    }
    assert.doesNotMatch(chooser().innerHTML,/SECRET|private\.invalid|cached\.cached|audio\.atmos/);
  } finally { closeDetail(); globalThis.groups = prior; }
});

test("playback gets the chosen row once, rejects unadmitted URLs and retires it with the selection", async () => {
  const prior = groups;
  const stream = { url:"https://private.invalid/a", name:"SECRET_NAME 720p HDR AV1" };
  globalThis.groups = [{transportUrl:"synthetic",addonName:"SECRET_ADDON",streams:[stream]}];
  updateSettings({[SEEN]:true});
  try {
    await open(); await toggle();
    const clicks = plays;
    const pending = handleDetailClick(host.querySelector(".stream"));
    assert.equal(plays,clicks+1,"no wait before play");
    await pending;
    const read = lastPlay.options.sourcePresentation;
    assert.equal(typeof read,"function");
    assert.equal(read("https://private.invalid/no"),null);
    // Once the row has been drawn, reading the sheet must never look at provider text again.
    Object.defineProperty(stream,"name",{get(){ throw new Error("parsed twice"); }});
    const facts = read(stream.url);
    assert.equal(facts.quality,"720p");
    assert.deepEqual(facts.facts,["AV1"]);
    assert.equal(facts.showsCached,false);
    assert.doesNotMatch(JSON.stringify(facts),/SECRET|private\.invalid/);
    assert.equal(read(stream.url),facts);
    activeProfile().kids = true;
    assert.equal(read(stream.url),null);
    activeProfile().kids = false;
    const profile = addProfile("Other","B");
    try { assert.equal(read(stream.url),null); } finally { deleteProfile(profile.id); }
    closeDetail();
    assert.equal(read(stream.url),null);
  } finally { activeProfile().kids = false; closeDetail(); globalThis.groups = prior; }
});

for (const event of ["vortx:profile-changed","vortx:addons-changed"]) {
  test(`an open source chooser and the selected source retire immediately on ${event}`, async () => {
    const key = "vortx.web.addons.v1", previous = store.get(key);
    const addon = {transportUrl:"https://private.invalid/manifest.json"};
    const grant = granted => {
      if (event === "vortx:addons-changed") store.set(key,JSON.stringify(granted ? [addon.transportUrl] : []));
      else activeProfile().kids = !granted;
      window.dispatchEvent(new Event(event));
    };
    const show = async () => {
      await openDetail(host,[addon],"movie","fixture");
      await new Promise(resolve => setImmediate(resolve));
      await toggle();
    };
    store.set(key,JSON.stringify([addon.transportUrl]));
    try {
      updateSettings(BADGE_DEFAULTS);
      await show();
      grant(true);
      assert.ok(chooser(),"a sync with the same viewer and installation does not cancel a choice");
      grant(false);
      assert.ok(!chooser(),"the modal must disappear before another click");
      assert.equal(getSettings()[SEEN],false);
      grant(true);
      assert.ok(!chooser());
      updateSettings({[SEEN]:true});
      await show();
      await handleDetailClick(host.querySelector(".stream"));
      const { url, options } = lastPlay;
      assert.ok(options.sourcePresentation(url));
      grant(false); grant(true);
      assert.equal(options.sourcePresentation(url),null,"a revoked source cannot regain its previous viewer");
    } finally {
      closeDetail();
      activeProfile().kids = false;
      if (previous === undefined) store.delete(key); else store.set(key,previous);
    }
  });
}

const markField = index => host.querySelector(`select[data-mark="${index}"]`);
function chooseMark(field, value) {
  field.value = value;
  field.dispatchEvent(new FakeEvent("change", { bubbles: true }));
}

test("personal source badges preview real facts without changing order, warning labels or what plays", async () => {
  const previous = groups;
  globalThis.groups = [{ transportUrl:"synthetic", addonName:"Lamp", streams:[
    { url:"https://media.invalid/a", name:"Film 4K DV HEVC", description:"WEB-DL 18.4 GB" },
    { url:"https://media.invalid/b", name:"Film 1080p CAM" },
  ] }];
  try {
    updateSettings({ ...BADGE_DEFAULTS, [SEEN]:true });
    await open(); await toggle();
    const before = sourceIds(), count = plays;
    assert.equal(before.length,2);
    assert.equal(host.querySelector("[data-personal-mark]"), null);
    closeDetail();
    renderSettings(host);
    const star = markField(0);
    assert.ok(star);
    assert.equal(host.querySelectorAll("select[data-mark]").length,3);
    assert.match(star.getAttribute("aria-label"), /star/i);
    assert.doesNotMatch(star.textContent,/verified|protected|cache|instant|playable|service|direct|CAM/i);
    const shared = JSON.stringify(getSettings());
    star.focus();
    chooseMark(star,"4K");
    assert.equal(document.activeElement,star);
    const preview = host.querySelector("[data-mark-preview]");
    assert.match(preview.textContent,/4K.*My star/);
    chooseMark(markField(1),"1080p");
    assert.match(preview.textContent,/1080p.*My heart/);
    chooseMark(markField(2),"HEVC");
    assert.match(preview.textContent,/HEVC.*My diamond/);
    assert.equal(JSON.stringify(getSettings()),shared);
    assert.doesNotMatch((await import("./store.ts")).exportBackup(),/source-marks|My star|HEVC/);
    for (const style of ["classic","plain","tinted"]) {
      updateSettings({ [STYLE]:style, compactLabels:style === "plain" });
      await open(); await toggle();
      assert.deepEqual(sourceIds(),before);
      const [a,b] = host.querySelectorAll(".stream");
      assert.match(a.textContent,/My star.*My diamond/);
      assert.doesNotMatch(a.textContent,/My heart/);
      assert.match(b.textContent,/My heart/);
      assert.match(b.getAttribute("aria-label"),/cam/i);
      assert.match(document.getElementById(a.getAttribute("aria-describedby")).textContent,/My star.*My diamond/);
      if (style !== "classic") assert.ok(b.querySelector('[data-badge="warning.cam"]'));
      assert.equal(plays,count);
      if (style === "tinted") {
        await handleDetailClick(b);
        assert.equal(lastPlay.url,"https://media.invalid/b");
        assert.doesNotMatch(JSON.stringify(lastPlay.options.sourcePresentation(lastPlay.url)),/My heart|source-marks/);
      }
      closeDetail();
    }
    renderSettings(host);
    for (let i = 0; i < 3; i++) chooseMark(markField(i),"off");
    assert.equal([...store.keys()].some(key => key.startsWith("vortx.web.source-marks.")),false);
    assert.equal(host.querySelector("[data-personal-mark]"),null);
  } finally { globalThis.groups = previous; closeDetail(); updateSettings({ compactLabels:false }); }
});

test("deferred file alternatives cannot restore another tab's retired personal marks", async () => {
  const previous = globalThis.groups;
  const { useAddonOrder } = getSettings();
  updateSettings({ useAddonOrder: true });
  globalThis.groups = [{ ...previous[0], streams: Array.from({ length: 85 }, (_, i) => ({
    name: "[RD+] 4K WEB-DL", url: "https://media.invalid/" + i + ".mp4", fileIdx: 0, infoHash: "cd".repeat(20),
  })) }];
  renderSettings(host);
  chooseMark(markField(0),"4K");
  const key = [...store.keys()].find(k => k.startsWith("vortx.web.source-marks."));
  try {
    await open(); await toggle();
    assert.ok(host.querySelector("[data-row-marks]"));
    store.delete(key);
    window.dispatchEvent(Object.assign(new Event("storage"),{key}));
    assert.equal(host.querySelector("[data-row-marks]"),null);
    for (const [selector,index] of [['[data-action="source-alternatives"]',40],
      ['[data-action="source-route-page"][data-page="1"]',80]]) {
      await handleDetailClick(host.querySelector(selector));
      const row = host.querySelector('.stream[data-index="' + index + '"]');
      assert.ok(row);
      assert.equal(row.getAttribute("aria-describedby"),null);
      assert.equal(host.querySelector("[data-row-marks]"),null);
    }
  } finally { closeDetail(); store.delete(key); globalThis.groups = previous; updateSettings({ useAddonOrder }); }
});

test("a delayed storage event cannot restore revoked marks during a badge batch", async () => {
  await withBadgeFrames(async ({jobs,frame,drain}) => {
    globalThis.groups = [{ ...groups[0], streams:Array.from({length:12},(_,i) => ({
      name:"Film 4K HEVC", url:"https://media.invalid/" + i + ".mp4"
    })) }];
    renderSettings(host);
    chooseMark(markField(0),"4K");
    const key = [...store.keys()].find(k => k.startsWith("vortx.web.source-marks."));
    const get = localStorage.getItem;
    try {
      await open(); await toggle(); frame();
      const existing = host.querySelectorAll("[data-row-marks]");
      assert.equal(existing.length,12);
      let reads = 0, batches = 0;
      localStorage.getItem = k => { if (k === key) ++reads; return get(k); };
      while (jobs.size && batches < 12) { ++batches; frame(); }
      assert.equal(jobs.size,0);
      assert.equal(reads,batches,"one mark read per batch while marks stay current");
      assert.ok(existing.every(node => node.isConnected &&
        node.closest(".stream").getAttribute("aria-describedby") === node.id));
      await toggle(); await toggle(); frame();
      const rows = host.querySelectorAll(".stream");
      assert.equal(rows.length,12);
      assert.ok(rows.every(row => row.querySelector("[data-personal-mark]") && row.hasAttribute("aria-describedby")));
      rows[0].focus();
      reads = 0;
      store.delete(key); // Another tab committed, but its storage event has not arrived.
      frame();
      assert.equal(host.querySelectorAll("[data-row-marks]").length,0);
      assert.ok(rows.every(row => !row.hasAttribute("aria-describedby")));
      assert.equal(reads,1,"one mark read for the page, not one per source");
      drain();
      assert.ok(rows.every(row => row.querySelector('[data-badge="quality.4k"]')));
      assert.equal(host.querySelectorAll("[data-personal-mark]").length,0);
      assert.equal(document.activeElement,rows[0]);
      assert.equal(reads,1,"retired choices require no further reads");
    } finally {
      localStorage.getItem = get;
      store.delete(key);
    }
  });
});

test("a mounted preview, stale select and rendered personal descriptions retire on viewer changes", async () => {
  const key = "vortx.web.activeProfile.v1", owner = activeProfile().id;
  const swap = id => {
    store.set(key,id);
    window.dispatchEvent(Object.assign(new Event("storage"),{key}));
  };
  renderSettings(host);
  const old = markField(0);
  assert.ok(old);
  chooseMark(old,"4K");
  const record = [...store.keys()].find(key => key.startsWith("vortx.web.source-marks."));
  const saved = store.get(record);
  swap("removed");
  assert.equal(host.querySelector("[data-personal-mark]"),null);
  swap(owner);
  chooseMark(old,"720p");
  assert.equal(store.get(record),saved);
  try {
    await open(); await toggle();
    const row = host.querySelector(".stream");
    assert.ok(row.querySelector("[data-personal-mark]"));
    swap("removed");
    assert.equal(host.querySelector("[data-personal-mark]"),null);
    assert.equal(row.getAttribute("aria-describedby"),null);
    swap(owner);
    assert.equal(host.querySelector("[data-personal-mark]"),null);
  } finally { closeDetail(); store.delete(record); swap(owner); }
});

test("a storage switch during Settings cannot place another viewer's badges under the previous name", async () => {
  const { setActiveProfile } = await import("./profiles.ts");
  const original = activeProfile().id, get = localStorage.getItem;
  const other = addProfile("Second","B");
  try {
    renderSettings(host);
    chooseMark(markField(0),"4K");
    setActiveProfile(original);
    let switched = false;
    localStorage.getItem = key => {
      if (!switched && key.startsWith("vortx.source-checks.")) {
        switched = true;
        store.set("vortx.web.activeProfile.v1", other.id);
      }
      return get(key);
    };
    renderSettings(host);
    assert.ok(switched);
    assert.doesNotMatch(host.querySelector(".settings-identity").textContent,/Second/);
    assert.equal(host.querySelector("[data-personal-mark]")?.textContent ?? "","");
    assert.ok(!markField(0));
  } finally {
    localStorage.getItem = get;
    setActiveProfile(original);
    deleteProfile(other.id);
    for (const key of store.keys()) if (key.startsWith("vortx.web.source-marks.")) store.delete(key);
  }
});

const badgePackKey = () => [...store.keys()].find(key => key.startsWith("vortx.web.source-badges."));
const openPackEditor = () => {
  const button = host.querySelector('[data-action="badge-layout"]');
  if (button.getAttribute("aria-expanded") === "false") button.click();
};
const packField = selector => host.querySelector("[data-badge-editor] " + selector);
const packButton = (op,key) => packField('[data-badge-op="' + op + '"]' + (key ? '[data-key="' + key + '"]' : ""));
const choose = (op,key) => {
  const button = packButton(op,key);
  assert.ok(button && !button.disabled,op);
  button.focus();
  button.click();
};
const fillPackField = (selector, value) => {
  const field = packField(selector);
  field.value = value;
  field.dispatchEvent(new FakeEvent("input",{bubbles:true}));
};
const packOrder = ["quality","range","audio","sourceType","codec","direct","size","seeders","languages"];
const importedPack = {version:1,style:"tinted",order:[...packOrder].reverse(),hidden:["range"],tints:{audio:"#E9AC55"}};

test("layout editing previews real filename facts, reorders with remote focus, colours and resets without account writes", async () => {
  updateSettings(BADGE_DEFAULTS);
  const shared = JSON.stringify(getSettings());
  try {
    renderSettings(host);
    assert.ok(host.querySelector("[data-badge-editor]"));
    openPackEditor();
    fillPackField("[data-badge-filename]","Example.2160p.DV.Remux.HEVC.mkv");
    const preview = () => packField("[data-badge-preview]");
    assert.match(preview().textContent,/4K.*DV.*Remux.*HEVC/);
    assert.equal(packButton("up","quality").disabled,true);
    const styleScope = () => host.querySelector('[data-action="badge-style"]').closest(".settings-row").querySelector(".settings-scope").textContent;
    assert.equal(styleScope(),"This profile");
    choose("up","codec");
    assert.equal(styleScope(),"This profile on this browser");
    assert.equal(document.activeElement,packButton("up","codec"));
    assert.match(preview().textContent,/4K.*DV.*HEVC.*Remux/);
    choose("visibility","range");
    assert.doesNotMatch(preview().textContent,/DV/);
    assert.equal(packButton("visibility","range").getAttribute("aria-pressed"),"false");
    choose("preset","essentials");
    assert.deepEqual(JSON.parse(store.get(badgePackKey())).hidden,["sourceType","codec","direct","seeders"]);
    choose("preset","technical");
    assert.ok(handleSettingsClick(host.querySelector('[data-style="tinted"]')));
    const swatch = host.querySelector('[data-category="audio"][data-tint]');
    assert.ok(handleSettingsClick(swatch));
    assert.equal(JSON.parse(store.get(badgePackKey())).tints.audio,swatch.dataset.tint);
    assert.equal(JSON.stringify(getSettings()),shared);
    assert.equal(styleScope(),"This profile on this browser");
    choose("reset");
    assert.equal(styleScope(),"This profile");
    assert.equal(badgePackKey(),undefined);
    assert.equal(JSON.stringify(getSettings()),shared);
  } finally { if (badgePackKey()) store.delete(badgePackKey()); }
});

test("import previews before replacement, cancels stale work and applies the same layout to Detail without autoplay", async () => {
  const previous = groups, count = plays;
  globalThis.groups = [{transportUrl:"synthetic",addonName:"Lamp",streams:[
    {url:"https://media.invalid/a",name:"Episode 4K DV HEVC",description:"WEB-DL 18.4 GB"},
    {url:"https://media.invalid/b",name:"Episode 1080p CAM"},
  ]}];
  try {
    updateSettings(BADGE_DEFAULTS);
    renderSettings(host);
    openPackEditor();
    fillPackField("[data-badge-json]",JSON.stringify(importedPack));
    choose("review");
    assert.ok(packField("[data-badge-review]").querySelector('[data-badge="quality.4k"]'));
    assert.equal(badgePackKey(),undefined);
    choose("cancel");
    assert.equal(badgePackKey(),undefined);
    fillPackField("[data-badge-json]",JSON.stringify(importedPack));
    choose("review");
    fillPackField("[data-badge-json]","{}");
    assert.ok(!packButton("apply") || packButton("apply").hidden || packButton("apply").disabled);
    choose("review");
    assert.match(packField("[data-badge-status]").textContent,/invalid|unsupported/i);
    assert.equal(badgePackKey(),undefined);
    fillPackField("[data-badge-json]",JSON.stringify(importedPack));
    choose("review");
    choose("apply");
    assert.deepEqual(JSON.parse(store.get(badgePackKey())),importedPack);
    assert.equal(getSettings()[STYLE],"classic");
    assert.match(packField("[data-badge-status]").textContent,/imported/i);
    await open(); await toggle();
    assert.equal(chooser(),null);
    const [a,b] = host.querySelectorAll(".stream");
    assert.match(a.innerHTML,/data-badge="size".*data-badge="codec.hevc".*data-badge="quality.4k"/);
    assert.doesNotMatch(a.innerHTML,/range.dv/);
    assert.match(a.getAttribute("aria-label"),/Lamp.*Web link.*gigabytes.*HEVC.*4K Ultra HD/);
    assert.ok(b.querySelector('[data-badge="warning.cam"]'));
    assert.equal(plays,count);
    closeDetail();
    renderSettings(host);
    openPackEditor();
    const read = packField("[data-badge-json]");
    assert.equal(read.value ?? "","");
    choose("export");
    assert.deepEqual(JSON.parse(packField("[data-badge-json]").value),importedPack);
    const old = packButton("visibility","quality");
    const original = activeProfile().id;
    const next = addProfile("Badge viewer","B");
    try {
      assert.equal(host.querySelector("[data-badge-json]"),null);
      old.click();
      renderSettings(host);
      assert.equal(packButton("visibility","range").getAttribute("aria-pressed"),"true");
      assert.equal([...store.keys()].filter(k=>k.startsWith("vortx.web.source-badges.")).length,1);
    } finally {
      (await import("./profiles.ts")).setActiveProfile(original);
      deleteProfile(next.id);
    }
  } finally { closeDetail(); globalThis.groups=previous; if (badgePackKey()) store.delete(badgePackKey()); }
});

test("a cancelled URL or file import cannot replace a later preview, and profile retirement wipes the input", async () => {
  const original = globalThis.fetch;
  let resolveLink, signal, resolveFile;
  const wait = () => new Promise(resolve => setImmediate(resolve));
  try {
    globalThis.fetch = (_url, options) => { signal = options.signal; return new Promise(resolve => { resolveLink = resolve; }); };
    renderSettings(host);
    const opener = host.querySelector('[data-action="badge-layout"]');
    assert.equal(opener.getAttribute("aria-expanded"),"false");
    opener.click();
    assert.equal(opener.getAttribute("aria-expanded"),"true");
    assert.equal(signal,undefined);
    fillPackField("[data-badge-link]","https://example.org/badges.json");
    assert.equal(signal,undefined);
    choose("load");
    assert.equal(signal.aborted,false);
    choose("cancel");
    assert.equal(signal.aborted,true);
    const file = packField("[data-badge-file]");
    file.files = [{size:80,arrayBuffer:()=>new Promise(resolve=>{resolveFile=resolve;})}];
    file.dispatchEvent(new FakeEvent("change",{bubbles:true}));
    fillPackField("[data-badge-json]",JSON.stringify(importedPack));
    choose("review");
    resolveFile(new TextEncoder().encode("{}").buffer);
    resolveLink(Response.json({...importedPack,style:"classic"}));
    await wait();
    assert.ok(packField("[data-badge-review]").querySelector('[data-badge="quality.4k"]'));
    assert.equal(badgePackKey(),undefined);
    const field = packField("[data-badge-json]");
    window.dispatchEvent(new Event("vortx:profile-changed"));
    assert.equal(field.value,"");
    assert.equal(host.querySelector("[data-badge-json]"),null);
  } finally { globalThis.fetch = original; }
});

test("an owner change between saving preview state and repaint cannot disclose the previous viewer's filename", async () => {
  const { setActiveProfile } = await import("./profiles.ts");
  const original = activeProfile().id, other = addProfile("New viewer","B");
  const get = localStorage.getItem;
  try {
    setActiveProfile(original);
    renderSettings(host);
    openPackEditor();
    fillPackField("[data-badge-filename]","Private.filename.2026.4K.mkv");
    let reads = 0;
    localStorage.getItem = key => {
      if (key === "vortx.web.activeProfile.v1" && ++reads === 3) store.set(key,other.id);
      return get(key);
    };
    renderSettings(host);
    assert.match(host.querySelector(".settings-identity").textContent,/New viewer/);
    assert.doesNotMatch(packField("[data-badge-filename]").value,/Private/);
    assert.equal(host.querySelector('[data-action="badge-layout"]').getAttribute("aria-expanded"),"false");
  } finally {
    localStorage.getItem = get;
    setActiveProfile(original);
    deleteProfile(other.id);
  }
});

test("custom layouts suppress hidden badges on the initial text paint and deferred art pass, including compact all-hidden rows", async () => {
  const { badgePackEditor } = await import("./sourceBadges.ts");
  await withBadgeFrames(async ({drain}) => {
    const editor = badgePackEditor(activeProfile());
    try {
      updateSettings({compactLabels:true});
      assert.ok(editor.save({...importedPack,hidden:packOrder}));
      await open(); await toggle();
      const first = host.querySelector(".stream");
      assert.ok(first.querySelector(".stream-name"));
      assert.doesNotMatch(first.querySelector(".stream-meta").textContent,/DV|HEVC|4K/);
      first.focus();
      drain();
      assert.equal(document.activeElement,first);
      assert.equal(first.querySelector(".source-badge"),null);
      assert.ok(host.querySelector('[data-badge="warning.cam"]'));
    } finally { editor.save(null); }
  });
});

test("foreign layouts are projected for review, blocked storage leaves the old choices visible and never applies untrusted fields", () => {
  const set = localStorage.setItem;
  try {
    renderSettings(host);
    openPackEditor();
    choose("preset","all");
    const previous = store.get(badgePackKey());
    fillPackField("[data-badge-json]",JSON.stringify({filters:[
      {name:"DV",isEnabled:false,tagColor:"#123456",pattern:"(.*)+"},
      {name:"<img>",isEnabled:true,tagColor:"#123456"},
    ]}));
    choose("review");
    const review = packField("[data-badge-review]");
    assert.match(review.textContent,/Mapped 1 category\b/);
    assert.match(review.textContent,/Range.*#123456/);
    assert.match(review.textContent,/first matching filter.*visibility and colour/i);
    assert.doesNotMatch(review.innerHTML,/<img|\.\*\)\+/);
    localStorage.setItem = key => { if (key === badgePackKey()) throw Error("quota"); };
    choose("apply");
    assert.match(packField("[data-badge-status]").textContent,/could not save/i);
    assert.equal(store.get(badgePackKey()),previous);
    assert.equal(packButton("visibility","range").getAttribute("aria-pressed"),"true");
  } finally {
    localStorage.setItem = set;
    if (badgePackKey()) store.delete(badgePackKey());
  }
});

test("copy contains only the portable layout and falls back to selectable text when clipboard is unavailable", async () => {
  const navigator = Object.getOwnPropertyDescriptor(globalThis,"navigator");
  let copied;
  try {
    renderSettings(host);
    openPackEditor();
    fillPackField("[data-badge-filename]","Private.name.4K.mkv");
    Object.defineProperty(globalThis,"navigator",{configurable:true,value:{clipboard:{writeText: async raw=>{copied=raw;}}}});
    choose("copy");
    await new Promise(resolve => setImmediate(resolve));
    assert.deepEqual(Object.keys(JSON.parse(copied)).sort(),["hidden","order","style","tints","version"]);
    assert.doesNotMatch(copied,/Private|mkv/);
    globalThis.navigator.clipboard = undefined;
    choose("copy");
    const field = packField("[data-badge-json]");
    assert.equal(document.activeElement,field);
    assert.equal(field.value,copied);
    choose("review");
    assert.equal(packButton("apply").getAttribute("aria-describedby"),packField("[data-badge-review]").id);
    packButton("cancel").dispatchEvent(keydown("Escape"));
    assert.equal(packField("[data-badge-review]").hidden,true);
    assert.equal(badgePackKey(),undefined);
  } finally {
    if (navigator) Object.defineProperty(globalThis,"navigator",navigator);
    else delete globalThis.navigator;
  }
});

test("the player source model carries remembered release labels from the same snapshot as the list", async () => {
  const {webReleaseMemory} = await import("./usenetReleaseMemory.ts");
  const previous = groups;
  const streams = [
    {url:"https://media.invalid/good",name:"Usenet 4K"},
    {url:"https://media.invalid/dead",name:"Usenet 1080p"},
  ];
  globalThis.groups = [{...previous[0],streams}];
  try {
    webReleaseMemory.recordPlayed(streams[0]);
    webReleaseMemory.recordDead(streams[1]);
    await open(); await toggle();
    assert.equal(host.querySelector(".qtag-played")?.textContent,"Played fine");
    assert.equal(host.querySelector(".qtag-dead")?.textContent,"Unavailable");
    await handleDetailClick(host.querySelector(".stream"));
    const {url,options} = lastPlay;
    assert.deepEqual(options.browse.sources(url).map(row=>row.release),["Played fine","Unavailable"]);
    webReleaseMemory.forgetAll();
    assert.deepEqual(options.browse.sources(url).map(row=>row.release),[null,null]);
    closeDetail();
    assert.deepEqual(options.browse.sources(url),[]);
  } finally {
    webReleaseMemory.forgetAll();
    closeDetail();
    globalThis.groups = previous;
  }
});

test("source guidance updates only the matching clear release in place and survives a later badge frame", async () => {
  await withBadgeFrames(async ({frame, drain}) => {
    const url = "https://media.invalid/same.mp4?key=synthetic";
    const clear = {name:"Release 1080p H264 AAC",url};
    const other = {name:"Different release 720p H264 AAC",url};
    const blocked = {...clear,drm:true};
    globalThis.groups = [{transportUrl:"synthetic",addonName:"Lamp",streams:[clear,other,blocked]}];
    updateSettings({[STYLE]:"tinted", [SEEN]:true, useAddonOrder:true});
    await open(); await toggle(); frame();
    const [chosen,alternate,protectedRow] = host.querySelectorAll(".stream");
    chosen.focus();
    await handleDetailClick(chosen);
    const check = (selected, ...unrelated) => {
      assert.match(selected.textContent,/Last to start here/);
      assert.match(selected.getAttribute("aria-label"),/Last to start here/);
      for (const item of unrelated) {
        assert.doesNotMatch(item.textContent,/Last to start here/);
        assert.doesNotMatch(item.getAttribute("aria-label"),/Last to start here/);
      }
    };
    lastPlay.options.onSourceOutcome(url,{kind:"played",width:1920,height:1080});
    check(chosen,alternate,protectedRow);
    drain();
    check(chosen,alternate,protectedRow);
    assert.equal(document.activeElement,chosen);
    await toggle(); await toggle();
    check(...host.querySelectorAll(".stream"));
  });
});
