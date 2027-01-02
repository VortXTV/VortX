import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Exercise the real Detail -> play -> failure -> sibling -> next episode path.
// Only the add-on response, account storage and browser media device are simulated.
const route = globalThis.episodeRoute = {};
const store = `export const installedUrls=()=>globalThis.episodeRoute.providers?.map(a=>a.transportUrl) ?? [], captureProgressAdmission=()=>{ const id=globalThis.episodeRoute.viewer; const current=()=>globalThis.episodeRoute.viewer===id;
    if (globalThis.episodeRoute.child) current.childPlayback=current;
    return current; },
  recordProgress=(_,at,duration,admit,source)=>{
    globalThis.episodeRoute.progress?.push([at,duration]);
    globalThis.episodeRoute.keys?.push(source);
  }, cwPosition=id=>globalThis.episodeRoute.saved?.[id] ?? 0, completedMovieIds=()=>null, completedEpisodeIds=()=>new Set(),
  cwProgressForEpisodes=ids=>ids.map(()=>0), cwResumeId=()=>null, inLibrary=()=>false, toggleLibrary=()=>{},
  hasNativeAccountProjection=()=>false, canEditAccountWatchlist=()=>false, inAccountWatchlist=()=>false, setAccountWatchlist=()=>false;`;
const playerURL = JSON.stringify(new URL("./player.ts", import.meta.url).href);
const detailMocks = {
  // The catalogue is copied for the actual visit. Mutate that mounted
  // inventory in the stale-request probes, not the provider's original.
  "../lib/player": `export * from ${playerURL};
    import { play as open } from ${playerURL};
    export function play(...args) {
      globalThis.episodeRoute.session = args.find(o => o?.browse);
      return open(...args);
    }`,
  "../lib/addon": `export const fetchMeta=async(_,type,id,opts)=>{
      const { catalogue, meta } = globalThis.episodeRoute;
      if (catalogue) opts?.received?.(catalogue,false);
      return meta;
    }, fetchSimilar=async()=>[],
    fetchStreams=async(_,type,id,opts)=>globalThis.episodeRoute.read(id,opts), fetchSubtitles=async()=>[];`,
  "../lib/store": store,
  "../lib/skip": "export const fetchSkipSegments=async()=>[];",
  "../lib/trailer": "export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>'';",
  "./board": "export const posterCard=()=>'';",
};
const playerMocks = {
  "./store": store,
  "./subtitleTimingStore": "export const timingKey=()=>null,loadTiming=()=>null,saveTiming=()=>{};",
};
registerHooks({ resolve(specifier, context, next) {
  const src = context.parentURL?.endsWith("/views/detail.ts") ? detailMocks[specifier] :
    context.parentURL?.endsWith("/lib/player.ts") ? playerMocks[specifier] : undefined;
  return src ? { url:"data:text/javascript," + encodeURIComponent(src), shortCircuit:true } : next(specifier, context);
} });
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.fetch = async () => { throw new Error("No network in an episode fixture"); };
globalThis.window = Object.assign(new EventTarget(), {
  setTimeout: () => 1, clearTimeout() {}, setInterval: () => 1, clearInterval() {},
});
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base:HTMLElement, createElement: tag => tag === "video" ? makeVideo() : undefined });
dom.FakeElement.prototype.append = function (...nodes) { for (const node of nodes) this.appendChild(node); };
dom.FakeElement.prototype.replaceChildren = function (...nodes) { this.textContent = ""; this.append(...nodes); };
globalThis.document = dom.document;
document.documentElement.style = { setProperty() {}, removeProperty() {} };
function makeVideo() {
  const v = Object.assign(new dom.FakeElement("video"), {
    duration:1500, currentTime:0, paused:true, muted:false, volume:1, ended:false, error:null, seeking:false,
    playbackRate:1, readyState:4, buffered:{ length:0 }, textTracks:[], canPlayType:type => type === "application/vnd.apple.mpegurl" ? "maybe" : "", load() {},
    async play() { this.paused = false; this.dispatchEvent(new FakeEvent("play")); },
    pause() { if (!this.paused) { this.paused = true; this.dispatchEvent(new FakeEvent("pause")); } },
  });
  Object.defineProperty(v, "src", {
    get() { return this.getAttribute("src") ?? ""; },
    set(url) { this.setAttribute("src", url); this.currentSrc = url; route.opens.push(url); },
  });
  return v;
}
const host = document.createElement("div"), detail = document.createElement("div");
host.id = "player";
host.className = "hidden";
document.body.appendChild(host);
document.body.appendChild(detail);
const player = await import("./player.ts");
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { getSettings, updateSettings } = await import("./settings.ts");
const { resetBingeStreak } = await import("./stillWatching.ts");
const video = () => host.querySelector("video");
const flush = () => new Promise(resolve => setImmediate(resolve));
function row(n, version) {
  const hidden = route.quality === "unstated" || (route.quality === "remaining unstated" && n === 2 && version !== 1);
  const filename = "Harbour.S01E0" + n + (hidden ? "." : ".2160p.") + "WEB-DL.V" + version + ".x264-Crew.mp4";
  return { name:hidden ? "[RD+]" : "[RD+] 4K", url:"https://media.invalid/" + filename,
    behaviorHints:{ filename, bingeGroup:"edition", videoSize:3_000_000_000 } };
}
function playing() {
  const v = video();
  Object.assign(v, { videoWidth:3840, videoHeight:2160 });
  v.dispatchEvent(new FakeEvent("playing"));
  return v;
}
async function start(t, member = row, settings = {}, firstTitle = "Episode 1", manual = false, frame = playing, serve, opening = 1, afterGrid) {
  resetBingeStreak();
  updateSettings({ audioLang:"en", preferredAudioOnly:true, onlineSkipSuggestions:false, stillWatchingPrompt:false, ...settings });
  route.opens = [];
  route.meta = { id:"tt7", type:"series", name:"Harbour", videos:[1, 2, 3].map(n =>
    ({ id:"tt7:1:" + n, season:1, episode:n, title:n === 1 ? firstTitle : "Episode " + n })) };
  route.read = serve ?? ((id, opts) => {
    const n = +id.at(-1);
    const streams = n === 2 ? [1, 2, 3].map(i => member(n, i)) : [member(n, opts.refind ? 2 : 1)];
    return [{ transportUrl:"a", addonName:"A", streams }, { transportUrl:"b", addonName:"B", streams:[member(n, 9)] }];
  });
  t.after(() => { player.close(); closeDetail(); });
  await openDetail(detail, route.providers ?? [], "series", "tt7");
  afterGrid?.();
  const button = document.createElement("button");
  button.setAttribute("data-action", "open-episode");
  button.setAttribute("data-video-id", "tt7:1:" + opening);
  await handleDetailClick(button);
  await flush();
  if (manual) {
    await handleDetailClick(detail.querySelector('[data-action="toggle-sources"]'));
    await flush();
  }
  await handleDetailClick(detail.querySelector(manual ?
    '[data-action="play-stream"][data-base="a"][data-index="0"]' : '[data-action="play-best"]'));
  await flush();
  assert.equal(video()?.src, member(opening, 1).url);
  return frame();
}
for (const [previous, incoming] of [[576, 480], [540, 480], [480, 576], [576, 360], [720, 480]]) {
  test("DVD continuity across Next · " + previous + " to " + incoming, async t => {
    function dvd(n, slot) {
      const original = row(n, slot);
      const filename = original.behaviorHints.filename.replace("2160p.WEB-DL", "480p.DVDRip");
      return { ...original, name:"[RD+] 480p", description:"Audio: English", url:"https://media.invalid/" + filename,
        behaviorHints:{ ...original.behaviorHints, filename } };
    }
    const decode = height => {
      const v = video();
      Object.assign(v, { videoWidth:height === 720 ? 1280 : 720, videoHeight:height });
      v.dispatchEvent(new FakeEvent("loadedmetadata"));
      v.dispatchEvent(new FakeEvent("playing"));
      return v;
    };
    await start(t, dvd, {}, undefined, false, () => decode(previous));
    await next();
    const address = dvd(2, 1).url;
    if (previous === 720 && video()?.src !== address) return;
    assert.equal(video()?.src, address);
    const second = decode(incoming);
    await flush();
    assert.equal(video() === second && video()?.src === address && !second.paused, previous <= 576 && incoming >= 480);
  });
}

for (const setting of ["compatible audio", "disallowed audio", "narrow size limit", "wide size limit"]) {
  test("a playback preference reply checks the new episode against live rules: " + setting, async t => {
    const { audioLang, preferredAudioOnly, maxFileSizeGB } = getSettings();
    t.after(() => updateSettings({ audioLang, preferredAudioOnly, maxFileSizeGB }));
    const copy = (n, version) => ({ ...row(n, version), description:"Audio: English · 3 GB" });
    const first = await start(t, copy, { audioLang:"", preferredAudioOnly:false, maxFileSizeGB:0 });
    const allowed = setting === "compatible audio" || setting === "wide size limit";
    updateSettings(setting.includes("audio") ? { audioLang:allowed ? "en" : "fr", preferredAudioOnly:!allowed }
      : { maxFileSizeGB:allowed ? 4 : 1 });
    await next();
    if (allowed) assert.equal(video()?.src, copy(2, 1).url);
    else assert.ok(!video() || video() === first, "current restrictions come first");
  });
}

for (const event of ["vortx:profile-changed", "storage", "vortx:addons-changed"]) {
  test("only a lost local viewer can retire a playing episode during sync (" + event + ")", async t => {
    route.viewer = "one";
    route.progress = [];
    t.after(() => { delete route.viewer; delete route.progress; });
    const first = await start(t);
    const notify = () => window.dispatchEvent(new CustomEvent(event, { detail: { fromSync: true } }));
    notify();
    assert.equal(video(), first);
    assert.equal(player.isPlayerOpen(), true);
    const count = route.opens.length, saved = route.progress.length;
    route.viewer = "two";
    notify();
    assert.equal(player.isPlayerOpen(), false);
    assert.equal(first.paused, true);
    assert.equal(first.isConnected, false);
    Object.assign(first, { currentTime:first.duration, ended:true });
    first.dispatchEvent(new FakeEvent("ended"));
    await flush();
    assert.equal(route.opens.length, count);
    assert.equal(route.progress.length, saved);
  });
}
// These tests model a second deliberate gesture after playing or trying
// mirrors. Fake media and fake network both finish in a single event turn.
function laterGesture(t) {
  const later = Date.now() + 1000;
  t.mock.method(Date,"now",() => later);
}
async function next() {
  host.querySelector("#pl-next").click();
  await flush();
}
async function fail() {
  const v = video();
  v.error = { code:3 };
  v.dispatchEvent(new FakeEvent("error"));
  await flush();
}
function drawer(n) {
  host.querySelector("#pl-browse").click();
  const card = host.querySelectorAll(".pb-episode")[n - 1];
  card.onclick();
  if (card.isConnected) card.onclick();
}
for (const action of ["Next","EOF","drawer"]) for (const mode of ["episode","missing","valid"]) {
  test("watched group and 116 alternatives (" + action + ", " + mode + ")", async t => {
    route.quality = "";
    const member = (episode, copy) => {
      const item = row(episode,copy);
      item.description = "Audio: English";
      if (copy !== 1) {
        item.behaviorHints.filename = item.behaviorHints.filename.replace("-Crew","-Other");
        item.url = item.url.replace("-Crew","-Other");
        item.behaviorHints.bingeGroup = "other"+copy;
      }
      return item;
    };
    const first = await start(t,member,{},undefined,true);
    const others = Array.from({ length:116 }, (_,i) => member(2,i + 2));
    const streams = mode === "missing" ? others : [member(mode === "episode" ? 3 : 2,1),...others];
    let reads = 0;
    route.read = () => { reads++; return [{ transportUrl:"a",addonName:"A",streams }]; };
    if (action === "EOF") {
      Object.assign(first, { currentTime:first.duration, ended:true });
      first.dispatchEvent(new FakeEvent("ended"));
    } else if (action === "drawer") drawer(2);
    else await next();
    await flush();
    if (mode === "valid") assert.equal(video()?.src,member(2,1).url);
    else assert.ok(others.some(row => row.url === video()?.src));
    assert.equal(reads,1);
  });
}
for (const mode of ["same host","other host","other installation"]) {
  test("a child can advance to another release on the watched host only (" + mode + ")", async t => {
    const { activeProfile } = await import("./profiles.ts");
    const viewer = activeProfile();
    viewer.kids = route.child = true;
    const { installedUrls } = await import("./store.ts");
    const catalogue = route.catalogue = { transportUrl:installedUrls()[0],manifest:{id:"meta",name:"Meta",resources:["meta","stream"]} };
    route.providers = [catalogue];
    const key = "vortx.web.profiles.v1", prior = localStorage.getItem(key);
    localStorage.setItem(key,JSON.stringify([viewer]));
    t.after(() => {
      if (prior === null) localStorage.removeItem(key); else localStorage.setItem(key,prior);
      delete viewer.kids; delete route.child; delete route.providers; delete route.catalogue;
    });
    route.quality = "";
    const serve = async id => [{ transportUrl:catalogue.transportUrl, addonName:"Meta", streams:[row(+id.at(-1),1)] }];
    await start(t,row,{},undefined,false,playing,serve);
    const candidate = row(2,2);
    candidate.behaviorHints.bingeGroup = "another";
    candidate.behaviorHints.filename = candidate.behaviorHints.filename.replace("-Crew","-Other");
    candidate.url = candidate.url.replace("-Crew","-Other");
    if (mode === "other host") candidate.url = candidate.url.replace("media.invalid","elsewhere.invalid");
    route.read = () => [{ transportUrl:mode === "other installation" ? "b" : catalogue.transportUrl,addonName:"A",streams:[row(3,1),candidate] }];
    await next();
    assert.deepEqual(route.opens,mode === "same host" ? [row(1,1).url,candidate.url] : [row(1,1).url]);
  });
}
function recoveryFile(n, kind, key) {
  const item = row(n || 1,1);
  let file = item.behaviorHints.filename;
  if (!n) file = file.replace("S01E01","2026");
  if (kind.includes("mkv")) file = file.replace(".mp4",".mkv");
  if (kind.includes("HEVC")) file = file.replace("x264","HEVC");
  item.behaviorHints.filename = file;
  const path = kind.startsWith("proxy") ? "api/v1/proxy/e.auth." + key :
    kind.startsWith("playback") ? "api/v1/debrid/playback/config/-/" + key : key;
  item.url = "https://media.invalid/" + path + "/" + file;
  return item;
}
async function startRepair(t, n, kind, fresh, manual = false, source = episode => recoveryFile(episode,kind,"old")) {
  route.quality = "";
  route.providers = [{ transportUrl:"a",manifest:{id:"a",name:"A",resources:["stream"]} }];
  t.after(() => { delete route.providers; });
  const reads = [];
  const serve = (id, opts) => {
    const episode = n === 0 ? 0 : +id.at(-1);
    if (opts.refind) reads.push(episode);
    return [{transportUrl:"a",addonName:"A",streams:opts.refind ? fresh(reads.length) : [source(episode)]}];
  };
  if (n) {
    const first = await start(t,(episode, copy) => copy === 1 ? source(episode) : recoveryFile(episode,kind,"other"),{},undefined,manual);
    route.read = serve;
    if (n === 2) { await next(); playing(); }
    else assert.equal(video(),first);
  } else {
    route.opens = [];
    route.meta = {id:"tt9",type:"movie",name:"Harbour"};
    route.read = serve;
    t.after(() => { player.close(); closeDetail(); });
    await openDetail(detail, route.providers, "movie", "tt9"); await flush();
    if (manual) { await handleDetailClick(detail.querySelector('[data-action="toggle-sources"]')); await flush(); }
    await handleDetailClick(detail.querySelector(manual ?
      '[data-action="play-stream"][data-base="a"][data-index="0"]' : '[data-action="play-best"]'));
    await flush();
    playing();
  }
  assert.equal(video().src,source(n).url);
  return reads;
}
async function interrupt(at, code = 2, message = "") {
  const old = video();
  old.currentTime = at;
  old.dispatchEvent(new FakeEvent("timeupdate"));
  old.error = {code,message};
  old.paused = true;
  old.dispatchEvent(new FakeEvent("error"));
  old.dispatchEvent(new FakeEvent("pause"));
  await flush();
  return old;
}
for (const n of [2,1,0]) for (const kind of ["proxy mkv","proxy mp4","playback mkv","direct mkv","proxy HEVC mkv","playback mp4"]) {
  for (const action of ["fresh","same","manual"]) {
    test("a witnessed direct file recovers in Detail and player (" + n + ", " + kind + ", " + action + ")", async t => {
      const candidate = recoveryFile(n,kind,action === "fresh" ? "new" : "old");
      const reads = await startRepair(t,n,kind,() => [candidate],action === "manual" && n !== 2);
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      const old = await interrupt(300);
      if (action !== "fresh") await waitForRepair(t,5000);
      assert.deepEqual(reads,[n]);
      assert.notEqual(video(),old);
      assert.equal(video()?.src,candidate.url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,300);
      assert.equal(player.isPlayerOpen(),true);
      if (n !== 2 && action === "same") {
        const before = route.opens.length;
        await interrupt(301);
        await waitForRepair(t,4999);
        assert.equal(route.opens.length,before,"no tight loop on a second interruption");
        assert.equal(player.isPlayerOpen(),true);
        await waitForRepair(t,1);
        assert.equal(route.opens.length,before+1);
        assert.deepEqual(reads,[n],"a short outage reuses the verified file");
        assert.equal(video().src,candidate.url);
        video().dispatchEvent(new FakeEvent("loadedmetadata"));
        const recovered = playing();
        assert.equal(recovered.currentTime,301);
        recovered.currentTime = 303;
        recovered.dispatchEvent(new FakeEvent("timeupdate"));
        assert.equal(recovered.paused,false);
      }
    });
  }
}
for (const mismatch of ["episode","path","other origin","size","team","duplicate","sample","denied","disabled","transport"]) {
  test("proxy renewal holds a contradictory " + mismatch + " reply", async t => {
    const kind = "proxy mkv";
    const row = recoveryFile(mismatch === "episode" ? 2 : 1,kind,"new");
    if (mismatch === "path") row.url = row.url.replace("S01E01","S01E02");
    if (mismatch === "other origin") row.url = row.url.replace("media.invalid","other.invalid");
    if (mismatch === "size") row.behaviorHints.videoSize++;
    if (mismatch === "team") row.behaviorHints.filename = row.behaviorHints.filename.replace("Crew","Other");
    if (mismatch === "sample") row.title = "Sample";
    if (mismatch === "disabled") row.behaviorHints.notWebReady = true;
    if (mismatch === "transport") row.url = row.url.replace("api/v1/proxy","redirect");
    const reads = await startRepair(t,1,kind,() => mismatch === "duplicate" ? [row,{...row,url:row.url + "?sig=fresh"}] : [row]);
    await interrupt(300,2,mismatch === "denied" ? "403 Forbidden" : "");
    assert.deepEqual(reads,mismatch === "denied" ? [] : [1]);
    assert.equal(route.opens.length,1);
  });
}

for (const change of ["sample","other audio","access denied","unknown format","disabled","another group","conflicting duplicate"]) {
  test("an unchanged proxy needs a confirmed network retry (" + change + ")", async t => {
    const candidate = recoveryFile(1,"proxy mkv","old");
    if (change === "sample") candidate.title = "Sample";
    if (change === "other audio") candidate.description = "Audio: French";
    if (change === "another group") candidate.behaviorHints.bingeGroup = "other";
    if (change === "disabled") candidate.behaviorHints.notWebReady = true;
    await startRepair(t,1,"proxy mkv",() => change === "conflicting duplicate" ? [candidate,{...candidate,title:"Sample"}] : [candidate]);
    await interrupt(300,change === "unknown format" ? 4 : 2,change === "access denied" ? "403" : "");
    assert.equal(route.opens.length,1);
  });
}
for (const n of [0,1,2]) {
  test("a measured proxy MKV with a masked failure can renew (" + n + ")", async t => {
    const candidate = recoveryFile(n,"proxy mkv","new");
    const reads = await startRepair(t,n,"proxy mkv",() => [candidate]);
    await interrupt(300,4);
    assert.deepEqual(reads,[n]);
    assert.equal(video()?.src,candidate.url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,300);
  });
}

async function openingRepair(t, mode, seeking) {
  const n = mode === "first" ? 1 : 2;
  if (mode === "sibling") {
    await start(t);
    await next();
    playing();
    await interrupt(300,3);
    assert.equal(video()?.src,row(n,2).url);
  } else {
    const fresh = recoveryFile(n,"proxy mkv",mode === "same" ? "old" : "new");
    await startRepair(t,n,"proxy mkv",() => [fresh]);
    if (mode === "same") t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(300);
    if (mode === "same") await waitForRepair(t,5000);
    assert.equal(video()?.src,fresh.url);
  }
  const v = video();
  if (seeking) {
    v.seeking = true;
    v.dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(v.currentTime,300);
  }
  return v;
}
for (const mode of ["first","same","fresh","sibling"]) for (const seeking of [false,true]) {
  for (const action of ["Next","drawer","Previous","Back"]) {
    if (mode === "first" && action === "Previous") continue;
    test("viewer navigates during repair (" + mode + ", " + action + ", seeking " + seeking + ")", async t => {
      const v = await openingRepair(t,mode,seeking);
      laterGesture(t);
      const serve = route.read;
      const pending = [];
      route.read = (id,opts) => new Promise(resolve => { pending.push(() => resolve(serve(id,opts))); });
      const count = route.opens.length;
      if (action === "Previous") assert.equal(player.handlePlayerGamepad({action:"previous"}),true);
      else if (action === "Next") await next();
      else drawer(3);
      await flush();
      assert.ok(pending.length,"the viewer requested a listing");
      if (action === "Back") player.close();
      v.seeking = false;
      v.dispatchEvent(new FakeEvent(seeking ? "seeked" : "loadedmetadata"));
      await flush();
      assert.equal(player.isPlayerOpen(),action !== "Back","old seek completion cannot cancel a pending choice");
      for (const finish of pending) finish();
      await flush();
      if (action === "Back") {
        assert.equal(player.isPlayerOpen(),false);
        assert.equal(route.opens.length,count);
        return;
      }
      const target = action === "Previous" ? 1 : mode === "first" && action === "Next" ? 2 : 3;
      assert.equal(video()?.src,mode === "sibling" ? row(target,1).url : recoveryFile(target,"proxy mkv","old").url);
      assert.equal(route.opens.length,count + 1);
    });
  }
  if (seeking) for (const skip of ["rew","ff","pause and rewind","unrequested clamp"]) {
    test("resume target during repair (" + mode + ", " + skip + ")", async t => {
      const v = await openingRepair(t,mode,true);
      if (skip.startsWith("pause")) v.pause();
      if (skip === "unrequested clamp") v.currentTime = 290;
      else host.querySelector(skip === "ff" ? "#pl-ff" : "#pl-rew").click();
      const goal = skip === "ff" ? 310 : 290;
      assert.equal(v.currentTime,goal);
      v.seeking = false;
      v.dispatchEvent(new FakeEvent("seeked"));
      if (skip.startsWith("pause")) host.querySelector("#pl-play")?.click();
      await flush();
      if (skip === "unrequested clamp") {
        assert.notEqual(video(),v,"a bad seek still rejects the replacement");
        return;
      }
      assert.equal(video()?.src,v.src);
      assert.ok(video() === v);
      assert.equal(playing().currentTime,goal);
      assert.equal(player.isPlayerOpen(),true);
    });
  }
}
for (const changed of ["listing","filter","wrong episode","other owner"]) {
  test("a viewer request during repair rejects a changed " + changed, async t => {
    const picked = recoveryFile(2,"proxy mkv","new");
    await startRepair(t,2,"proxy mkv",() => [picked]);
    await interrupt(300);
    assert.equal(video()?.src,picked.url);
    const count = route.opens.length;
    if (changed === "filter") updateSettings({audioLang:"it"});
    const candidate = recoveryFile(changed === "wrong episode" ? 2 : 3,"proxy mkv","new");
    if (changed === "listing") candidate.behaviorHints.bingeGroup = "different";
    route.read = () => [{transportUrl:changed === "other owner" ? "b" : "a",addonName:"A",streams:[candidate]}];
    await next();
    assert.equal(route.opens.length,count);
  });
}
for (const n of [2,1,0]) for (const visibility of ["active PiP","other PiP","hidden","PiP after failure","PiP retired"]) {
  for (const code of [2,4]) test("only the current Picture in Picture can renew hidden media (" + n + ", " + visibility + ", " + code + ")", async t => {
    const kind = "proxy mkv", fresh = recoveryFile(n,kind,"new");
    const reads = await startRepair(t,n,kind,() => [fresh]);
    const first = video();
    const pip = visibility === "active PiP" || visibility === "PiP retired";
    document.hidden = true;
    document.pictureInPictureElement = pip ? first : visibility === "other PiP" ? document.createElement("video") : null;
    t.after(() => { document.hidden = false; document.pictureInPictureElement = null; });
    const pending = interrupt(321,code);
    if (visibility === "PiP retired") document.pictureInPictureElement = null;
    await pending;
    assert.deepEqual(reads,pip ? [n] : []);
    if (visibility !== "active PiP") {
      assert.ok(video() === first);
      if (visibility === "PiP after failure") {
        document.pictureInPictureElement = first;
        first.dispatchEvent(new FakeEvent("enterpictureinpicture"));
      } else {
        document.hidden = false;
        document.dispatchEvent(new FakeEvent("visibilitychange"));
      }
      await flush();
    }
    assert.deepEqual(reads,[n]);
    assert.equal(video()?.src,fresh.url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,321);
    assert.equal(player.isPlayerOpen(),true);
  });
}
for (const remaining of [3,7]) for (const code of [2,3]) for (const phase of ["works","shorter","restart","Next","Back"]) {
  test("closing seconds preserve the same episode before " + phase + " (" + remaining + "s, " + code + ")", async t => {
    route.progress = [];
    t.after(() => { delete route.progress; });
    await start(t);
    await next();
    const original = playing();
    const at = original.duration - remaining;
    await interrupt(at,code);
    const alternate = video();
    assert.equal(alternate?.src,row(2,2).url);
    if (phase === "works" || phase === "shorter") {
      if (phase === "shorter") alternate.duration = at - 1;
      alternate.dispatchEvent(new FakeEvent("loadedmetadata"));
      await flush();
      if (phase === "shorter") {
        assert.equal(video()?.src,row(2,3).url,"a shorter copy cannot satisfy the seek");
        video().dispatchEvent(new FakeEvent("loadedmetadata"));
      } else assert.ok(video() === alternate);
      const resumed = playing();
      assert.equal(resumed.currentTime,at);
      assert.equal(route.progress.length,0);
      resumed.currentTime = resumed.duration;
      resumed.ended = true;
      resumed.dispatchEvent(new FakeEvent("ended"));
      await flush();
      assert.equal(video()?.src,row(3,1).url);
      assert.deepEqual(route.progress,[[resumed.duration,resumed.duration]]);
      return;
    }
    await fail();
    assert.equal(video()?.src,row(2,3).url);
    await fail();
    if (code === 2) {
      assert.equal(video()?.src,row(2,1).url,"one bounded return to the last playable file");
      await fail();
    }
    assert.equal(player.isPlayerOpen(),true);
    assert.equal(host.querySelector("#up-next")?.hidden,false);
    assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
    assert.equal(host.querySelector("#up-next-time")?.hidden,true);
    const count = route.opens.length;
    if (phase === "restart") route.read = id => [{transportUrl:"a",addonName:"A",streams:[row(+id.at(-1),4)]}];
    laterGesture(t);
    if (phase === "Back") player.close();
    else host.querySelector(phase === "Next" ? "#up-next-play" : "#up-next-stay").click();
    await flush();
    assert.deepEqual(route.progress,[],"an error never marks the episode watched");
    assert.equal(route.opens.length,count + (phase === "Back" ? 0 : 1));
    if (phase === "Next") assert.equal(video()?.src,row(3,1).url);
    if (phase === "restart") {
      assert.equal(video()?.src,row(2,4).url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,at - 10);
    }
  });
}
for (const mode of ["503", "429", "again", "Back", "next", "timeout"]) {
  test("an early-end Retry keeps the episode through a provider outage · " + mode, async t => {
    route.progress = [];
    t.after(() => { delete route.progress; });
    await startRepair(t, 2, "proxy mkv", () => []);
    const original = await interrupt(1497,4);
    assert.equal(host.querySelector("#up-next-stay")?.textContent, "Retry this episode");
    const restored = recoveryFile(2, "proxy mkv", "restored");
    const serve = route.read;
    const requests = [];
    let online = false;
    route.read = (id, opts) => {
      if (!opts.refind || !id.endsWith(":2")) return serve(id, opts);
      requests.push(id);
      return [{transportUrl:"a",addonName:"A",streams:online ? [restored] : [],
        issue:online ? undefined : mode === "timeout" ? "Request timed out" : "HTTP " + (mode === "429" ? 429 : 503)}];
    };
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now() + 1000});
    const click = async selector => { host.querySelector(selector).click(); await flush(); };
    await click("#up-next-stay");
    assert.equal(requests.length, 1);
    assert.equal(player.isPlayerOpen(), true);
    assert.equal(video(), original);
    if (mode === "Back") player.close();
    if (mode === "503" || mode === "429") online = true;
    for (const wait of mode === "429" ? [30000] : [5000, 15000, 30000]) {
      t.mock.timers.tick(wait - 1);
      await flush();
      if (wait <= 5000 || mode === "429") assert.equal(requests.length, 1);
      t.mock.timers.tick(1);
      await flush();
      if (online) break;
    }
    if (mode === "Back") {
      assert.equal(requests.length, 1);
      assert.equal(player.isPlayerOpen(), false);
      return;
    }
    if (!online) {
      assert.equal(requests.length, mode === "timeout" ? 1 : 4);
      assert.equal(host.querySelector("#up-next")?.hidden, false);
      assert.equal(host.querySelector("#up-next-stay")?.textContent, "Retry this episode");
      t.mock.timers.tick(60000);
      await flush();
      assert.equal(video(), original);
      online = true;
      if (mode === "next") {
        await click("#up-next-play");
        assert.equal(video()?.src, recoveryFile(3,"proxy mkv","old").url);
        return;
      }
      await click("#up-next-stay");
    }
    assert.equal(video()?.src, restored.url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime, 1487);
    assert.deepEqual(route.progress, []);
  });
}

for (const n of [1,2]) for (const replacement of ["new","none"]) {
  test("one closing episode uses the same-file listing before offering actions (" + n + ", " + replacement + ")", async t => {
    const fresh = recoveryFile(n,"proxy mkv","fresh");
    const reads = await startRepair(t,n,"proxy mkv",() => replacement === "new" ? [fresh] : []);
    await interrupt(1497,4);
    assert.deepEqual(reads,[n]);
    if (replacement === "new") {
      assert.equal(video()?.src,fresh.url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,1497);
    } else {
      assert.equal(player.isPlayerOpen(),true);
      assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
      laterGesture(t);
      host.querySelector("#up-next-play").click();
      await flush();
      assert.equal(video()?.src,recoveryFile(n + 1,"proxy mkv","old").url);
    }
  });
}
for (const n of [1,2]) for (const action of ["Back","Next","Retry","Resume","Pause","Seek","Stall again","Stay","Recover in place"]) {
  test("exhausted closing freeze keeps manual " + action + " without crediting episode " + n, async t => {
    const watches = new Set();
    let now = Date.now();
    t.mock.method(Date,"now",() => now);
    t.mock.method(window,"setInterval",(watch,ms) => {
      if (ms === 1000) watches.add(watch);
      return watch;
    });
    t.mock.method(window,"clearInterval",watch => watches.delete(watch));
    route.progress = [];
    t.after(() => { delete route.progress; });
    const kind = "proxy mkv";
    const reopen = action !== "Recover in place" && !["Back","Next","Retry"].includes(action);
    const reads = await startRepair(t,n,kind,() => reopen ? [recoveryFile(n,kind,"old")] : []);
    const first = video();
    first.currentTime = 1497;
    first.dispatchEvent(new FakeEvent("timeupdate"));
    first.readyState = 2;
    const stalled = async () => {
      for (let i = 0; i < 46; i++) {
        now += 1000;
        for (const poll of [...watches]) poll();
      }
      await flush();
    };
    await stalled();
    assert.deepEqual(reads,[n]);
    if (n === 2 || reopen) {
      assert.ok(video() && video() !== first);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,1497);
      video().dispatchEvent(new FakeEvent("timeupdate"));
      video().readyState = 2;
      await stalled();
    }
    assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
    assert.equal(host.querySelector("#up-next")?.hidden,false);
    const count = route.opens.length;
    await stalled();
    assert.equal(route.opens.length,count,"no endless retry");
    video().readyState = 3;
    if (!["Back","Next","Retry"].includes(action)) {
      const last = video();
      assert.equal(last.paused,false,"leave the last file loading");
      const waiting = () => {
        assert.equal(host.querySelector("#up-next-status")?.textContent,"Source ended early");
        assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
        assert.equal(host.querySelector("#up-next-time")?.hidden,true);
        assert.deepEqual(route.progress,[]);
        assert.equal(route.opens.length,count);
      };
      last.dispatchEvent(new FakeEvent("playing"));
      last.dispatchEvent(new FakeEvent("timeupdate"));
      waiting();
      if (action === "Pause") {
        last.pause();
        last.currentTime += 0.25;
        last.dispatchEvent(new FakeEvent("timeupdate"));
        await stalled();
        assert.equal(last.paused,true);
        waiting();
        await last.play();
        last.dispatchEvent(new FakeEvent("timeupdate"));
        waiting();
      }
      if (action === "Seek") {
        last.seeking = true;
        last.dispatchEvent(new FakeEvent("seeking"));
        last.currentTime += 0.5;
        last.dispatchEvent(new FakeEvent("timeupdate"));
        last.seeking = false;
        last.dispatchEvent(new FakeEvent("timeupdate"));
        last.dispatchEvent(new FakeEvent("seeked"));
        waiting();
      }
      last.currentTime += 0.5;
      last.dispatchEvent(new FakeEvent("timeupdate"));
      assert.equal(host.querySelector("#up-next-status")?.textContent,"Autoplay at end");
      assert.equal(host.querySelector("#up-next-stay")?.textContent,"Watch credits");
      assert.deepEqual(route.progress,[]);
      if (action === "Stall again") {
        last.readyState = 2;
        await stalled();
        waiting();
        return;
      }
      if (action === "Stay") host.querySelector("#up-next-stay").click();
      last.currentTime = last.duration;
      last.ended = true;
      last.dispatchEvent(new FakeEvent("ended"));
      await flush();
      assert.deepEqual(route.progress,[[1500,1500]]);
      assert.equal(route.opens.length,count + (action === "Stay" ? 0 : 1));
      if (action !== "Stay") assert.equal(video()?.src,recoveryFile(n + 1,kind,"old").url);
      return;
    }
    if (action === "Back") {
      assert.equal(player.dismissPlayerSurface(),false,"Back must leave the player rather than hide its only Retry");
      player.close();
    } else if (action === "Next") host.querySelector("#up-next-play").click();
    else {
      route.read = id => [{transportUrl:"a",addonName:"A",streams:[recoveryFile(+id.at(-1),kind,"new")]}];
      host.querySelector("#up-next-stay").click();
    }
    await flush();
    assert.deepEqual(route.progress,[]);
    assert.equal(route.opens.length,count + (action === "Back" ? 0 : 1));
    if (action === "Next") assert.equal(video()?.src,recoveryFile(n + 1,kind,"old").url);
    if (action === "Retry") {
      assert.equal(video()?.src,recoveryFile(n,kind,"new").url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,1487);
    }
  });
}
for (const kind of ["proxy mp4","playback mp4"]) for (const side of ["selected","reply"]) {
  for (const change of ["other origin","sample label","wrong episode","other audio","other group","index","query","encoded separator","custom folder","new route","other add-on"]) {
    test("token renewal requires the same admitted file (" + kind + ", " + side + ", " + change + ")", async t => {
      const bits = "yH_s3_Njs";
      const initial = n => tokenFile(n,kind,side === "selected" ? bits : "old");
      const fresh = tokenFile(1,kind,side === "reply" ? bits : "new");
      if (change === "other origin") fresh.url = fresh.url.replace("media.invalid","other.invalid");
      if (change === "sample label") fresh.description = "Sample";
      if (change === "wrong episode") fresh.title = "Harbour S01E03";
      if (change === "other audio") fresh.description = "Audio: French";
      if (change === "other group") fresh.behaviorHints.bingeGroup = "other";
      if (change === "index") fresh.fileIdx = 2;
      if (change === "query") fresh.url += "?season=1&episode=2";
      if (change === "encoded separator") fresh.url = fresh.url.replace("/Harbour","%2FHarbour");
      if (change === "custom folder") fresh.url = fresh.url.replace("/api/v1/","/other/S01E04/");
      if (change === "new route") fresh.url = "https://media.invalid/original/" + (side === "selected" ? "new" : bits) + "/" + fresh.behaviorHints.filename;
      await startRepair(t,1,kind,() => [fresh],false,initial);
      if (change === "other add-on") route.read = () => [{transportUrl:"b",addonName:"B",streams:[fresh]}];
      await interrupt(300,4);
      if (kind === "playback mp4" && change === "other origin") assert.equal(video()?.src,fresh.url);
      else assert.equal(route.opens.length,1);
    });
  }
}
function tokenFile(n, kind, bits) {
  const item = recoveryFile(n,kind,bits);
  if (bits === "sample") item.url = item.url.replace("/e.auth.sample/","/e.sample.first/");
  return item;
}
for (const kind of ["proxy mp4","playback mp4"]) {
  for (const action of ["EOF","Next","drawer"]) for (const which of [1,2]) {
    for (const token of ["FHBlQSm","yH_s3_Njs","yH-S07-Njs","agg_sample_bCD"]) {
      test("a provider code does not label the episode (" + kind + ", " + action + ", E" + which + ", " + token + ")", async t => {
        const item = n => tokenFile(n,kind,n === which ? token : "xFaTQ6d" + n);
        const first = await start(t,item);
        route.read = id => [{transportUrl:"a",addonName:"A",streams:[item(+id.at(-1))]}];
        if (action === "EOF") {
          Object.assign(first,{currentTime:first.duration,ended:true});
          first.dispatchEvent(new FakeEvent("ended"));
        } else if (action === "drawer") drawer(2);
        else await next();
        await flush();
        assert.deepEqual(route.opens,[item(1).url,item(2).url]);
      });
    }
  }
  for (const token of ["vT9wY5TqB1N-S03-a3sKf2YmL92","yH_s3_Njs",kind.startsWith("proxy") ? "sample" : "agg_sample_bCD"]) for (const side of ["selected","reply"]) {
    test("a measured renewal ignores a provider code (" + kind + ", " + side + ", " + token + ")", async t => {
      const fresh = tokenFile(1,kind,side === "reply" ? token : "new");
      const initial = n => tokenFile(n,kind,side === "selected" ? token : "old");
      const reads = await startRepair(t,1,kind,() => [fresh],false,initial);
      await interrupt(300,4);
      assert.deepEqual(reads,[1]);
      assert.equal(video()?.src,fresh.url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,300);
    });
  }
}
for (const kind of ["proxy mp4","playback mp4"]) for (const claim of ["audio","filename","heading","language allowed","mixed"]) {
  test("a provider code keeps My audio and real labels (" + kind + ", " + claim + ")", async t => {
    const first = tokenFile(1,kind,"kL_S07_rKf");
    const incoming = tokenFile(2,kind,"yH_s3_Njs");
    if (claim === "audio" || claim === "language allowed") incoming.description = "Audio: French";
    if (claim === "heading") incoming.title = "Harbour S01E03";
    if (claim === "mixed") incoming.description = "Audio: English, French";
    if (claim === "filename") {
      incoming.name += " English";
      incoming.behaviorHints.filename = incoming.behaviorHints.filename.replace(".V1.",".French.V1.");
      incoming.url = incoming.url.replace(".V1.",".French.V1.");
    }
    await start(t,() => tokenFile(1,kind,"kL_S07_rKf"),{preferredAudioOnly:claim !== "language allowed"});
    route.read = () => [{transportUrl:"a",addonName:"A",streams:[incoming]}];
    await next();
    assert.deepEqual(route.opens,["language allowed","mixed"].includes(claim) ? [first.url,incoming.url] : [first.url]);
  });
}
for (const action of ["EOF","Next","drawer"]) for (const [label, language] of [
  ["Behind.the.Scenes",""], ["Behind.the.Scenes","French"],
  ["(Behind.the.Scenes)","English"], ["[Behind.the.Scenes]","English"],
]) {
  test("a numbered bonus never replaces the full episode (" + action + ", " + label + ", " + language + ")", async t => {
    route.quality = "";
    const first = await start(t,row,{preferredAudioOnly:false});
    const bonus = row(2,1), full = row(2,2);
    bonus.behaviorHints.filename = bonus.behaviorHints.filename.replace("2160p",label + ".2160p");
    bonus.url = "https://media.invalid/" + bonus.behaviorHints.filename;
    bonus.description = "Audio: English";
    if (language) full.description = "Audio: " + language;
    if (language === "English") {
      full.behaviorHints.filename = full.behaviorHints.filename.replace("-Crew","-Other");
      full.url = "https://media.invalid/" + full.behaviorHints.filename;
    }
    route.read = () => [{transportUrl:"a",addonName:"A",streams:[bonus,full]}];
    if (action === "EOF") {
      Object.assign(first,{currentTime:first.duration,ended:true});
      first.dispatchEvent(new FakeEvent("ended"));
    } else if (action === "drawer") drawer(2);
    else await next();
    await flush();
    assert.equal(video()?.src,full.url);
    video().audioTracks = [{enabled:true,language:language === "English" ? "en" : "fr",kind:"main"}];
    playing(); await flush();
    assert.equal(video()?.src,full.url);
    assert.equal(video()?.paused,false);
    assert.equal(route.opens.includes(bonus.url),false);
  });
}
for (const action of ["EOF","Next","drawer"]) for (const mode of ["known","unlabelled","other team English","eight alternatives","strict later match",
  "use available track","late inventory","unlabelled late inventory","commentary","descriptions","main-desc","Descriptive Audio","Audio-Description",
  "strict","strict at decoder","low picture"]) {
  test("episode audio fallback in real Detail and player (" + action + ", " + mode + ")", async t => {
    route.quality = "";
    const auxiliary = ["commentary","descriptions","main-desc","Descriptive Audio","Audio-Description"].includes(mode);
    const member = (episode, copy) => {
      const item = row(episode,copy);
      if (episode === 2 && ["known","strict","late inventory","use available track"].includes(mode)) item.description = "Audio: French";
      if (episode === 2 && mode === "other team English" && copy > 1) {
        item.description = "Audio: English";
        item.behaviorHints.filename = item.behaviorHints.filename.replace("-Crew","-Other");
        item.url = item.url.replace("-Crew","-Other");
      }
      return item;
    };
    const first = await start(t,member,{ audioLang:auxiliary ? "" : "en", preferredAudioOnly:mode.startsWith("strict") });
    const third = [row(3,1),row(3,2)];
    third[0].description = "Audio: French";
    third[1].description = "Audio: English";
    const read = route.read;
    route.read = (id, opts) => {
      if (id.endsWith(":3")) return [{ transportUrl:"a",addonName:"A",streams:third }];
      if (mode === "eight alternatives") return [{transportUrl:"a",addonName:"A",streams:Array.from({length:9},(_,i) => member(2,i + 1))}];
      return read(id,opts);
    };
    if (action === "EOF") {
      Object.assign(first, { currentTime:first.duration, ended:true });
      first.dispatchEvent(new FakeEvent("ended"));
    } else if (action === "drawer") drawer(2);
    else await next();
    await flush();
    const main = (v, language) => {
      v.audioTracks = mode.endsWith("late inventory") ? [] : [{ enabled:true,language,
        kind:auxiliary && !mode.includes("Audio") ? mode : "main",label:mode.includes("Audio") ? mode : "" }];
      if (mode === "use available track") v.audioTracks.push({ enabled:false,language:"en",kind:"main" });
      Object.assign(v, { videoWidth:3840, videoHeight:mode === "low picture" ? 1080 : 2160 });
      v.dispatchEvent(new FakeEvent("loadedmetadata"));
      v.dispatchEvent(new FakeEvent("playing"));
    };
    const rejected = auxiliary || mode === "strict" || mode === "strict at decoder" || mode === "low picture";
    const attempts = mode === "strict" ? 0 : rejected ? 3 : mode === "strict later match" ? 2 : 1;
    for (let i = 0; i < attempts; i++) {
      assert.equal(video()?.src,member(2,i + 1).url);
      main(video(),mode === "strict later match" && i === 1 ? "en" : "fr");
      await flush();
    }
    assert.equal(route.opens.length,attempts + 1);
    if (mode === "strict") {
      if (action === "EOF") {
        assert.ok(!video());
        assert.match(detail.textContent,/Episode 2/);
        assert.ok(detail.querySelector('[data-action="refresh-sources"]'));
      } else {
        assert.equal(video(),first,"no source passes the explicit filter, keep the current episode");
        assert.equal(player.isPlayerOpen(),true);
      }
      return;
    }
    assert.equal(player.isPlayerOpen(),!rejected);
    if (rejected) return;
    assert.equal(video()?.paused,false);
    if (mode.endsWith("late inventory")) {
      video().audioTracks = [{enabled:true,language:"fr",kind:"main"}];
      playing();
    }
    if (mode === "use available track") assert.equal(video().audioTracks[1].enabled,true);
    assert.equal(getSettings().audioLang,"en");
    // This is a deliberate second move, outside the double-press window.
    const later = Date.now() + 1000;
    t.mock.method(Date,"now",() => later);
    await next();
    assert.equal(video()?.src,third[1].url,"the fallback never changes the series language");
  });
}
for (const action of ["EOF","Next","drawer"]) for (const service of ["Comet","MediaFusion"]) {
  test("choice review checks provider coordinates before the filename (" + service + ", " + action + ")", async t => {
    route.quality = "";
    const member = (n,copy) => {
      const stream = row(n,copy);
      const season = n === 2 && copy === 2 ? 2 : 1;
      const number = n === 2 && copy === 1 ? 3 : n;
      const hash = "b".repeat(40);
      const provider = service === "Comet" ? "cfg/playback/" + hash + "/0/" + copy : "playback/realdebrid/" + hash;
      stream.url = "https://media.invalid/" + provider + "/" + season + "/" + number + "/" + stream.behaviorHints.filename;
      return stream;
    };
    const original = await start(t,member);
    if (action === "EOF") {
      Object.assign(original,{ currentTime:original.duration, ended:true });
      original.dispatchEvent(new FakeEvent("ended"));
    } else if (action === "drawer") drawer(2);
    else await next();
    await flush();
    assert.deepEqual(route.opens,[member(1,1).url,member(2,3).url]);
  });
}
for (const kind of ["direct to HLS","HLS to direct","HLS to HLS"]) for (const action of ["Next","drawer","EOF","stale"]) {
  test("episode choice checks the native playlist mount (" + kind + ", " + action + ")", async t => {
    route.quality = "";
    const prior = Object.getOwnPropertyDescriptor(globalThis,"navigator");
    Object.defineProperty(globalThis,"navigator",{ value:{userAgent:"iPhone Safari"}, configurable:true });
    t.after(() => Object.defineProperty(globalThis,"navigator",prior));
    const member = (n,copy) => {
      const stream = row(n,copy);
      if (n === 1 ? kind.startsWith("HLS") : kind.endsWith("HLS")) {
        stream.url = "https://media.invalid/v/" + n + "/" + copy + "/master.m3u8";
      }
      return stream;
    };
    const original = await start(t,member);
    if (action === "Next") await next();
    else if (action === "drawer") drawer(2);
    else {
      if (action === "stale") original.currentSrc = "https://other.invalid/master.m3u8";
      Object.assign(original,{ currentTime:original.duration, ended:true });
      original.dispatchEvent(new FakeEvent("ended"));
    }
    await flush();
    if (action === "stale") return assert.deepEqual(route.opens,[member(1,1).url]);
    assert.equal(video()?.src,member(2,1).url);
    playing(); await flush();
    assert.equal(video()?.src,member(2,1).url);
  });
}
for (const mirror of ["ja","en","fr","strict"]) {
  test("episode audio keeps the viewer's choice across a necessary mirror (" + mirror + ")", async t => {
    route.quality = "";
    await start(t,row,{ preferredAudioOnly:mirror === "strict" });
    const third = [row(3,1), row(3,2)];
    third[0].description = "Audio: English";
    third[1].description = "Audio: Japanese";
    const read = route.read;
    route.read = (id,opts) => id.endsWith(":3") ? [{ transportUrl:"a",addonName:"A",streams:third }] : read(id,opts);
    await next();
    const activate = tracks => {
      video().audioTracks = tracks;
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      playing();
    };
    activate([{enabled:true,language:"en"},{enabled:false,language:"ja"}]);
    host.querySelector("#pl-settings-btn").click();
    host.querySelector('[data-action="player-audio"][data-value="1"]').click();
    assert.equal(video().audioTracks[1].enabled,true);
    await fail();
    assert.equal(video()?.src,row(2,2).url);
    const tracks = [{enabled:true,language:mirror === "ja" ? "en" : mirror === "strict" ? "fr" : mirror}];
    if (mirror === "ja") tracks.push({enabled:false,language:"ja",label:"Japanese 5.1"});
    activate(tracks); await flush();
    if (mirror === "strict") return assert.equal(video()?.src,row(2,3).url);
    assert.equal(video()?.src,row(2,2).url,"keep the one playable main track on this admitted mirror");
    assert.equal(tracks.find(track => track.enabled)?.language,mirror);
    assert.equal(getSettings().audioLang,"en");
    laterGesture(t);
    await next();
    assert.equal(video()?.src,third[1].url,"a fallback must not become the next episode's preference");
  });
}
for (const action of ["Next","drawer","wait"]) {
  test("episode choice uses an accepted file after a decoder error only on request (" + action + ")", async t => {
    route.quality = "";
    const original = await start(t);
    original.paused = true;
    original.dispatchEvent(new FakeEvent("pause"));
    original.error = {code:3};
    original.dispatchEvent(new FakeEvent("error"));
    original.dispatchEvent(new FakeEvent("pause"));
    await flush();
    assert.deepEqual(route.opens,[row(1,1).url]);
    if (action === "drawer") drawer(2);
    else if (action === "Next") await next();
    else original.dispatchEvent(new FakeEvent("ended"));
    await flush();
    assert.equal(video()?.src,action === "wait" ? row(1,1).url : row(2,1).url);
  });
}
for (const action of ["EOF", "Next", "drawer"]) for (const shape of ["anime","query id","file index","proxy","audio","pack",
  "Comet","MediaFusion","StremThru","headings","switch"]) {
  test("episode recheck in real Detail and player skips a misleading first row (" + action + ", " + shape + ")", async t => {
    route.quality = "";
    const member = (episode, copy) => {
      const n = episode === 2 && copy === 1 ? 3 : episode;
      const item = row(n, copy);
      if (shape === "anime") {
        item.behaviorHints.filename = "[Crew] Harbour - 0" + n + " (2160p HEVC).mkv";
        item.url = "https://media.invalid/" + copy + "/" + encodeURIComponent(item.behaviorHints.filename);
      }
      if (shape === "query id") item.url = "https://cdn" + n + ".invalid/dl?id=k" + n + copy + "&sig=sign" + n;
      if (shape === "file index") item.url = "https://media.invalid/p/" + "a".repeat(40) + "/" + (n * 10 + copy);
      if (shape === "proxy") item.url = "https://worker.invalid/api/v1/proxy/e.signed.file" + n + copy + "/" + item.behaviorHints.filename;
      if (shape === "Comet") item.url = "https://media.invalid/cfg/playback/" + "a".repeat(40) + "/0/" + copy + "/1/" + n + "/" + item.behaviorHints.filename;
      if (shape === "MediaFusion") item.url = "https://media.invalid/play/realdebrid/KEY" + copy + "/" + "b".repeat(40) + "/1/" + n;
      if (shape === "StremThru") item.url = "https://media.invalid/realdebrid/" + "a".repeat(40) + "/" + copy + "/" + item.behaviorHints.filename;
      if (shape === "headings") item.description = "📄 " + item.behaviorHints.filename + "\nServer - 2\nRuntime - 58 min\nAdded 2026-12-30";
      if (shape === "switch") item.url = "https://media.invalid/api/v1/" + (n === 1 ? "proxy/e.part.code" : "debrid/playback/cfg/-/link" + copy) + "/" + item.behaviorHints.filename;
      if (shape === "audio") item.description = "WEB-DL DDP5.1 2160p\nAudio: English, Italian";
      if (shape === "pack") item.title = "Harbour S01 - S05\n📄 " + item.behaviorHints.filename;
      return item;
    };
    const original = await start(t,member);
    if (action === "EOF") {
      Object.assign(original, { currentTime:original.duration, ended:true });
      original.dispatchEvent(new FakeEvent("ended"));
    } else if (action === "drawer") drawer(2);
    else await next();
    await flush();
    assert.equal(video()?.src,member(2,2).url);
    await fail();
    assert.equal(video()?.src,member(2,3).url);
    assert.deepEqual(route.opens,[member(1,1).url,member(2,2).url,member(2,3).url]);
  });
}
for (const field of ["filename","description","split heading"]) for (const scenario of ["alone","filtered full","other episode","also full","actual title","chosen clip"]) {
  test("Retry distinguishes a full episode from its numbered bonus (" + field + ", " + scenario + ")", async t => {
    route.quality = "";
    const clip = (n, copy) => {
      const item = row(n,copy);
      if (field !== "filename") {
        const separator = field === "split heading" ? "\r\n" : " ";
        item.description = "Harbour S01E0" + n + separator + "Behind the Scenes\nAudio: English";
        return item;
      }
      item.behaviorHints.filename = item.behaviorHints.filename.replace("2160p","Behind.the.Scenes.2160p");
      item.url = "https://media.invalid/" + item.behaviorHints.filename;
      item.description = "Audio: English";
      return item;
    };
    const first = await start(t,scenario === "chosen clip" ? clip : row,{},
      scenario === "actual title" ? "Behind the Scenes" : undefined,scenario === "chosen clip");
    const bonus = clip(1,4), full = row(1,5);
    if (scenario === "filtered full") full.description = "Audio: French";
    const rows = [bonus];
    if (scenario === "other episode") rows.push(row(2,1));
    if (scenario === "also full" || scenario === "filtered full") rows.push(full);
    route.read = () => [{transportUrl:"a",addonName:"A",streams:rows}];
    Object.assign(first, { currentTime:1200, ended:true });
    first.dispatchEvent(new FakeEvent("ended"));
    host.querySelector("#up-next-stay").click(); await flush();
    const expected = scenario === "chosen clip" || scenario === "actual title" ? bonus :
      scenario === "also full" ? full : undefined;
    assert.deepEqual(route.opens.slice(1),expected ? [expected.url] : []);
  });
}
for (const mode of ["EOF", "Next", "all dead", "drawer", "Previous", "Retry", "Next during opening", "drawer during opening",
  "unstated", "remaining unstated"]) {
  test("real Detail and player keep the episode selection and its siblings (" + mode + ")", async t => {
    route.quality = mode;
    const first = await start(t);
    if (mode === "Retry") {
      Object.assign(first, { currentTime:1200, ended:true });
      first.dispatchEvent(new FakeEvent("ended"));
      const retry = host.querySelector("#up-next-stay");
      assert.equal(retry.textContent, "Retry this episode");
      retry.click(); await flush();
      assert.equal(video().src, row(1, 2).url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(video().currentTime, 1190);
      return;
    }
    if (mode === "EOF") {
      Object.assign(first, { currentTime:first.duration, ended:true });
      first.dispatchEvent(new FakeEvent("ended"));
    } else if (mode === "drawer") drawer(2);
    else await next();
    await flush();
    assert.equal(video()?.src, row(2, 1).url);
    await fail();
    assert.equal(video()?.src, row(2, 2).url);
    laterGesture(t);
    if (mode.endsWith("during opening")) {
      if (mode === "Next during opening") await next();
      else drawer(3);
      await flush();
      assert.equal(video()?.src, row(3, 1).url);
      return;
    }
    if (mode !== "Next") {
      await fail();
      assert.equal(video()?.src, row(2, 3).url);
    }
    if (mode === "all dead") {
      await fail();
      assert.equal(player.isPlayerOpen(), false);
      assert.ok(detail.querySelector('[data-action="play-stream"]'));
      assert.deepEqual(route.opens, [row(1, 1).url, ...[1, 2, 3].map(i => row(2, i).url)]);
      return;
    }
    playing();
    if (mode === "Previous") assert.equal(player.handlePlayerGamepad({ action:"previous" }), true);
    else await next();
    await flush();
    assert.equal(video()?.src, row(mode === "Previous" ? 1 : 3, 1).url);
    assert.ok(route.opens.every(url => !url.includes(".V9.")));
  });
}

for (const kind of ["playback mp4","proxy mp4","playback mkv","playback HEVC mp4","direct mp4"]) {
  for (const side of ["selected","reply","neutral"]) for (const n of kind === "playback mp4" ? [1,2] : [1]) {
    for (const query of kind === "playback mp4" ? ["","?token=1"] : [""]) {
      test("measured episode renewal keeps the delivery kind and ownership (" + kind + ", " + side + ", E" + n + query + ")", async t => {
        const token = kind === "direct mp4" ? "Zn0yuH16izMCGF3GMgYeSQ_s3_Avb9Xh9zR2caHlzL0TrgVb" : "yH_s3_Njs";
        const initial = i => recoveryFile(i,kind,side === "selected" ? token + "first" : "FHBlQSm");
        const fresh = recoveryFile(n,kind,side === "reply" ? token + "fresh" : "OTHER");
        fresh.url = fresh.url.replace("media.invalid","other.invalid") + query;
        await startRepair(t,n,kind,() => [fresh],false,initial);
        await interrupt(619.67,4);
        // Next uses the same episode-chain check for renewal as for the
        // original press. An added query cannot change that delivery.
        if ((n === 2 && query) || (kind !== "playback mp4" && kind !== "direct mp4")) {
          assert.ok(!route.opens.includes(fresh.url));
          return;
        }
        const first = [initial(1).url];
        if (n === 2) first.push(initial(2).url);
        assert.deepEqual(route.opens,[...first,fresh.url]);
        video().dispatchEvent(new FakeEvent("loadedmetadata"));
        assert.equal(playing().currentTime,619.67);
      });
    }
  }
}
for (const side of ["selected","reply"]) {
  for (const change of ["missing size","hash only","different size","missing group","empty group","missing filename",
    "different file","unverified final name","other delivery","wrong season","not HTTPS","private host","changed index",
    "alternative match","custom headers","unconfirmed query","expired signature","other add-on","proxy","full coordinate",
    "matching episode in another season","split episode in another season"]) {
    test("a renewed playback host needs independent file proof (" + side + ", " + change + ")", async t => {
      const member = (n,token) => {
        const item = recoveryFile(n,"playback mp4",token);
        if (change === "hash only") item.behaviorHints.videoHash = "0123456789abcdef";
        if (change === "hash only" || change === "missing size") delete item.behaviorHints.videoSize;
        if (change === "empty group") item.behaviorHints.bingeGroup = "  ";
        if (change === "missing group") delete item.behaviorHints.bingeGroup;
        return item;
      };
      const initial = n => member(n,side === "selected" ? "yH_s3_Njs" : "FHBlQSm");
      const fresh = member(1,side === "reply" ? "yH_s3_Njs" : "OTHER");
      fresh.url = fresh.url.replace("media.invalid","other.invalid");
      if (change === "missing filename") delete fresh.behaviorHints.filename;
      if (change === "different size") fresh.behaviorHints.videoSize++;
      if (change === "different file") fresh.url = fresh.url.replace("-Crew","-Other");
      if (change === "unverified final name") fresh.url = fresh.url.replace(/Harbour.*$/, "123456.mp4");
      if (change === "other delivery") fresh.url = fresh.url.replace("/api/v1/debrid/playback/config/-/","/");
      if (change === "wrong season") fresh.url = fresh.url.replace("S01E01","S03E01");
      if (change === "not HTTPS") fresh.url = fresh.url.replace("https:","http:");
      if (change === "private host") fresh.url = fresh.url.replace("other.invalid","127.0.0.1");
      if (change === "changed index") fresh.fileIdx = 4;
      if (change === "custom headers") fresh.behaviorHints.proxyHeaders = {request:{Accept:"*/*"}};
      if (change === "unconfirmed query") fresh.url += "?episode=1";
      if (change === "expired signature") fresh.url += "?exp=1000000000";
      if (change === "proxy") fresh.url = fresh.url.replace("debrid/playback/config/-/","proxy/e.auth.");
      if (change === "full coordinate") fresh.url = fresh.url.replace(/\/(?:yH_s3_Njs|OTHER)\//,"/yH_S03E01_Njs/");
      if (change === "matching episode in another season") fresh.url = fresh.url.replace(/\/(?:yH_s3_Njs|OTHER)\//,"/yH_S03-EP_01_Njs/");
      if (change === "split episode in another season") fresh.url = fresh.url.replace(/\/(?:yH_s3_Njs|OTHER)\//,"/yH_S03-EP.01_Njs/");
      const reply = [fresh];
      if (change === "alternative match") reply.push({...fresh,url:fresh.url.replace("other.invalid","copy.invalid")});
      await startRepair(t,1,"playback mp4",() => reply,false,initial);
      if (change === "other add-on") route.read = () => [{transportUrl:"b",addonName:"B",streams:reply}];
      await interrupt(300,4);
      assert.equal(route.opens.length,1);
    });
  }
}

for (const from of ["playback","direct","proxy"]) for (const to of ["playback","direct","proxy"]) {
  for (const host of ["same","other"]) for (const query of ["","?token=1"]) {
    test("a measured renewal keeps its verified delivery kind (" + from + " to " + to + ", " + host + query + ")", async t => {
      const kind = from + " mp4";
      const initial = i => recoveryFile(i,kind,"FHBlQSm");
      const fresh = recoveryFile(1,to + " mp4","OTHER");
      if (host === "other") fresh.url = fresh.url.replace("media.invalid","other.invalid");
      fresh.url += query;
      const reads = await startRepair(t,1,kind,() => [fresh],false,initial);
      await interrupt(619.67,4);
      assert.deepEqual(reads,[1]);
      if (from !== to || (from === "proxy" && host === "other")) {
        assert.deepEqual(route.opens,[initial(1).url]);
        return;
      }
      assert.deepEqual(route.opens,[initial(1).url,fresh.url]);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,619.67);
    });
  }
}
for (const kind of ["playback mp4","direct mp4"]) for (const language of ["English","French"]) {
  test("a measured renewal on a new CDN host still checks My audio (" + kind + ", " + language + ")", async t => {
    const initial = i => ({...recoveryFile(i,kind,"FHBlQSm"),description:"Audio: English"});
    const fresh = {...recoveryFile(1,kind,"OTHER"),description:"Audio: " + language};
    fresh.url = fresh.url.replace("media.invalid","other.invalid") + "?token=1";
    await startRepair(t,1,kind,() => [fresh],false,initial);
    assert.equal(getSettings().preferredAudioOnly,true);
    assert.equal(getSettings().audioLang,"en");
    await interrupt(619.67,4);
    assert.deepEqual(route.opens,language === "English" ? [initial(1).url,fresh.url] : [initial(1).url]);
  });
}

for (const kind of ["playback mp4","direct mp4","proxy mp4","playback mkv","proxy mkv"]) {
  for (const opaque of [false,true]) {
    if (opaque && (kind.startsWith("proxy") || kind.endsWith("mkv"))) continue;
    test("a measured renewal retains signed query rotation (" + kind + ", opaque " + opaque + ")", async t => {
      const create = (n,token) => {
        const item = recoveryFile(n,kind,"FHBlQSm");
        if (opaque) item.url = item.url.replace(item.behaviorHints.filename,"12345.mp4");
        item.url += "?token=" + token;
        return item;
      };
      const initial = i => create(i,"one");
      const fresh = create(1,"two");
      await startRepair(t,1,kind,() => [fresh],false,initial);
      await interrupt(300,4);
      assert.deepEqual(route.opens,[initial(1).url,fresh.url]);
    });
  }
}

for (const proof of ["hash","hash and size","neither","hash without group","size without group"]) for (const from of ["playback","direct"]) {
  for (const to of ["playback","direct"]) for (const mode of ["same","other","query","other signed","rotation"]) {
    if (mode === "rotation" && from !== to) continue;
    if (proof.endsWith("without group") && (from === to || (mode !== "query" && mode !== "other signed"))) continue;
    test("renewal respects verified MP4 route boundaries (" + proof + ", " + from + " to " + to + ", " + mode + ")", async t => {
      const member = (i,kind,key) => {
        const item = recoveryFile(i,kind + " mp4",key);
        if (proof.startsWith("hash")) item.behaviorHints.videoHash = "0123456789abcdef";
        if (!proof.includes("size")) delete item.behaviorHints.videoSize;
        if (proof.endsWith("without group")) {
          if (mode === "query") item.behaviorHints.bingeGroup = "  ";
          else delete item.behaviorHints.bingeGroup;
        }
        return item;
      };
      const initial = i => member(i,from,"FHBlQSm");
      const fresh = member(1,to,mode === "rotation" ? "FHBlQSm" : "OTHER");
      if (mode.startsWith("other")) fresh.url = fresh.url.replace("media.invalid","other.invalid");
      if (mode === "query" || mode === "other signed" || mode === "rotation") fresh.url += "?token=1";
      const reads = await startRepair(t,1,from + " mp4",() => [fresh],false,initial);
      await interrupt(300,4);
      assert.deepEqual(reads,[1]);
      const renew = from === to && (proof !== "neither" || mode === "rotation");
      assert.deepEqual(route.opens,renew ? [initial(1).url,fresh.url] : [initial(1).url]);
    });
  }
}

function transitionMember(n, delivery = "playback", prior = "absent", refresh = false) {
  const file = "Harbour.S01E0" + n + ".720p.WEB-DL.V1.x264-Crew.mp4";
  const item = {name:"[RD+] 720p",url:"https://test.invalid/media/" + file,
    behaviorHints:{filename:file,bingeGroup:"edition",videoSize:3_000_000_000}};
  if (n === 1) {
    if (prior === "absent") {
      delete item.behaviorHints.bingeGroup;
      delete item.behaviorHints.videoSize;
      item.behaviorHints.videoHash = "13579adbedbc3170";
    }
    if (prior === "blank") item.behaviorHints.bingeGroup = " ";
    const playback = (delivery === "playback") !== refresh;
    item.url = (refresh ? "https://media.invalid" : "https://test.invalid") +
      (playback ? "/api/v1/debrid/playback/config/-/" : "/f/") +
      (refresh ? "FHBlQSmfresh/" : "FHBlQSmfirst/") + file;
  }
  return item;
}

async function transition(t, initial, replies, action, strict = false, replacement) {
  route.providers = [{transportUrl:"a",manifest:{id:"a",name:"A",resources:["stream"]}}];
  t.after(() => { delete route.providers; });
  let renewals = 0, lookups = 0;
  const first = await start(t, () => initial, {preferredAudioOnly:strict},undefined,false,() => {
    const v = video();
    Object.assign(v,{videoWidth:1280,videoHeight:720,duration:625});
    v.dispatchEvent(new FakeEvent("playing"));
    return v;
  },(id,opts) => {
    if (!id.endsWith("1")) { lookups++; return replies; }
    if (opts.refind) renewals++;
    return [{transportUrl:"a",addonName:"A",streams:[opts.refind ? replacement ?? initial : initial]}];
  });
  if (action === "prepared") {
    first.currentTime = first.duration / 2;
    first.dispatchEvent(new FakeEvent("timeupdate"));
    await flush();
    assert.equal(lookups,1);
    assert.deepEqual(route.opens,[initial.url]);
  }
  if (action === "error next" || action === "error overlay") {
    route.progress = [];
    t.after(() => { delete route.progress; });
    await interrupt(619.5,4);
    assert.equal(renewals,1);
    assert.deepEqual(route.progress,[]);
    assert.deepEqual(route.opens,[initial.url]);
    assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
    if (action === "error overlay") host.querySelector("#up-next-play").click();
    else await next();
  } else if (action === "drawer") drawer(2);
  else if (action === "Next") await next();
  else {
    Object.assign(first,{currentTime:first.duration,ended:true});
    first.dispatchEvent(new FakeEvent("ended"));
  }
  await flush();
}

for (const delivery of ["playback","direct"]) for (const prior of ["absent","blank","fixed"]) {
  for (const action of ["error next","error overlay","automatic","prepared","Next","drawer"]) {
    test("an exact named release can move to a direct episode (" + delivery + ", " + prior + ", " + action + ")", async t => {
      const initial = transitionMember(1,delivery,prior), candidate = transitionMember(2);
      await transition(t,initial,[{transportUrl:"a",addonName:"A",streams:[candidate]}], action, false,
        transitionMember(1,delivery,prior,true));
      assert.deepEqual(route.opens,[initial.url,candidate.url]);
    });
  }
}

for (const action of ["Next","automatic"]) {
  for (const change of ["other host","other installation","other group","missing group","wrong team","wrong cut","wrong grade",
    "wrong episode","wrong series","wrong service","missing service","no identity","no prior proof","wrong hash","missing filename",
    "non-media link","query","proxy","auxiliary audio","My audio","English","separate mirrors","filtered duplicate",
    "partial response","prefer existing playback","alias","other named edition","same delivery on another host",
    "foreign only","mixed","wrong host before interruption","extra downloader","wrong leaf","multiple owners",
    "other hash","invalid hash","unsupported container","source flag","unknown group","supplement"]) {
    test("a named episode transfer checks the full reply (" + action + ", " + change + ")", async t => {
      const initial = transitionMember(1), candidate = transitionMember(2);
      const group = {transportUrl:"a",addonName:"A",streams:[candidate]};
      const alter = (before,after) => {
        candidate.url = candidate.url.replace(before,after);
        candidate.behaviorHints.filename = candidate.behaviorHints.filename.replace(before,after);
      };
      let admitted;
      switch (change) {
        case "alias": candidate.url = candidate.url.replace("/media/","/media%2F"); break;
        case "other named edition": alter("Harbour.","Harbour.UK."); break;
        case "foreign only": candidate.description = "Audio: French"; break;
        case "mixed": candidate.description = "Audio: French, Spanish, English"; admitted = candidate; break;
        case "wrong host before interruption": initial.url = initial.url.replace("test.invalid","elsewhere.invalid"); break;
        case "extra downloader": candidate.infoHash = "b".repeat(40); candidate.fileIdx = 2; break;
        case "wrong leaf": candidate.url = candidate.url.replace("E02","E03"); break;
        case "multiple owners": break;
        case "other hash": candidate.behaviorHints.videoHash = "0123456789abcdef"; admitted = candidate; break;
        case "invalid hash": candidate.behaviorHints.videoHash = "0000000000000000"; break;
        case "unsupported container": alter(".mp4",".mkv"); break;
        case "source flag": candidate.behaviorHints.notWebReady = true; break;
        case "unknown group": candidate.behaviorHints.bingeGroup = " "; break;
        case "supplement": candidate.behaviorHints.videoSize = 20_000_000; break;
        case "same delivery on another host":
          candidate.url = candidate.url.replace("test.invalid/media/","elsewhere.invalid/api/v1/debrid/playback/config/-/FHBlQSmnext/");
          break;
        case "other host": candidate.url = candidate.url.replace("test.invalid","elsewhere.invalid"); break;
        case "other installation": group.transportUrl = "b"; break;
        case "other group": initial.behaviorHints.bingeGroup = "elsewhere"; break;
        case "missing group": delete candidate.behaviorHints.bingeGroup; break;
        case "wrong team": alter("-Crew","-Other"); break;
        case "wrong cut": alter("V1","V2"); break;
        case "wrong grade": alter("WEB-DL","WEBRip"); break;
        case "wrong episode": alter("S01E02","S01E03"); break;
        case "wrong series": alter("Harbour","Another"); break;
        case "wrong service": candidate.name = "[TB+] 720p"; break;
        case "missing service": candidate.name = "720p"; break;
        case "no identity": delete candidate.behaviorHints.videoSize; break;
        case "no prior proof": delete initial.behaviorHints.videoHash; break;
        case "wrong hash": candidate.behaviorHints.videoHash = initial.behaviorHints.videoHash; break;
        case "missing filename": delete candidate.behaviorHints.filename; break;
        case "non-media link": candidate.url = candidate.url.replace("/media/","/resolve/"); break;
        case "query": candidate.url += "?redirect=true"; break;
        case "proxy": candidate.url = candidate.url.replace("/media/","/api/v1/proxy/e.auth.code/"); break;
        case "auxiliary audio": candidate.description = "Commentary only"; break;
        case "My audio": candidate.description = "Audio: French"; break;
        case "English": candidate.description = "Audio: English"; admitted = candidate; break;
        case "separate mirrors": group.streams.push({...candidate,url:candidate.url.replace("/media/","/files/")}); admitted = candidate; break;
        case "filtered duplicate": group.streams.push({...candidate,description:"Audio: French"}); break;
        case "partial response": group.incompleteIdentity = true; break;
        case "prefer existing playback":
          admitted = {...candidate,url:candidate.url.replace("/media/","/api/v1/debrid/playback/config/-/FHBlQSmnext/")};
          group.streams.push(admitted);
          break;
      }
      if (["other host","missing group","unknown group","wrong cut","no identity","no prior proof","foreign only",
        "wrong host before interruption","same delivery on another host","missing filename"].includes(change)) admitted = candidate;
      const response = change === "multiple owners" ? [group,{...group,addonName:"Duplicate",streams:[]}] : [group];
      await transition(t,initial,response,action,["My audio","English","filtered duplicate"].includes(change));
      assert.deepEqual(route.opens,admitted ? [initial.url,admitted.url] : [initial.url]);
    });
  }
}


for (const extension of ["m4v","mov","webm"]) for (const from of ["playback","direct"]) {
  for (const to of ["playback","direct"]) for (const host of ["same","other"]) {
    for (const query of ["","?token=1"]) {
      test("Web-ready episode renewal retains the delivery kind ("+[extension,from,to,host,query].join(", ")+")",async t=>{
        const member = (n,route,key) => {
          const row = recoveryFile(n,route,key);
          row.behaviorHints.filename = row.behaviorHints.filename.replace(".mp4","."+extension);
          row.url = row.url.replace(".mp4","."+extension);
          return row;
        };
        const initial = n => member(n,from,"FHBlQSm");
        const fresh = member(1,to,"OTHER");
        if (host === "other") fresh.url = fresh.url.replace("media.invalid","other.invalid");
        fresh.url += query;
        const reads = await startRepair(t,1,from,() => [fresh],false,initial);
        await interrupt(619.67,4);
        assert.deepEqual(reads,[1]);
        assert.deepEqual(route.opens,from === to ? [initial(1).url,fresh.url] : [initial(1).url]);
        if (from === to) {
          video().dispatchEvent(new FakeEvent("loadedmetadata"));
          assert.equal(playing().currentTime,619.67);
        }
      });
    }
  }
}

for (const n of [0,1]) for (const failure of ["offline provider","503","timeout","empty","invalid","403","404","cancelled"]) {
  test("a witnessed address distinguishes the provider response (" + n + ", " + failure + ")", async t => {
    const kind = "proxy mkv";
    await startRepair(t,n,kind,() => []);
    const { fetchStreams } = await import("./addon.ts");
    const opened = route.opens[0];
    let calls = 0;
    const serve = route.read;
    route.read = (id,opts) => opts.refind ? fetchStreams(route.providers,route.meta.type,id,opts) : serve(id,opts);
    t.mock.method(globalThis,"fetch",async () => {
      calls++;
      if (failure === "offline provider") throw new TypeError("Network error");
      if (failure === "timeout") throw new DOMException("Timeout","AbortError");
      if (failure === "empty") return Response.json({streams:[]});
      if (failure === "invalid") return Response.json({streams:[null]});
      return new Response(null,{status:failure === "cancelled" ? 503 : +failure});
    });
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const first = await interrupt(420);
    assert.equal(calls,1);
    if (failure === "cancelled") player.close();
    if (failure === "503" || failure === "offline provider") {
      t.mock.timers.tick(3999);
      await flush();
      assert.ok(video() === first,"allow the media server to recover too");
    }
    t.mock.timers.tick(5000);
    await flush();
    if (!["503","timeout","offline provider"].includes(failure)) {
      assert.deepEqual(route.opens,[opened]);
      return;
    }
    assert.deepEqual(route.opens,[opened,opened]);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,420);
    await interrupt(421);
    t.mock.timers.tick(5000);
    await flush();
    assert.equal(calls,1);
    assert.equal(route.opens.length,2);
  });
}

for (const n of [0,1]) for (const shape of ["no size","duplicate","no size changed","no size denied","no size decode"]) {
  test("a witnessed proxy reopens only the unchanged address (" + n + ", " + shape + ")", async t => {
    const kind = "proxy mkv";
    const make = (i,key = "old") => {
      const item = recoveryFile(i,kind,key);
      if (shape.startsWith("no size")) delete item.behaviorHints.videoSize;
      return item;
    };
    const candidate = make(n,shape === "no size changed" ? "new" : "old");
    await startRepair(t,n,kind,() => shape === "duplicate" ? [candidate,{...candidate}] : [candidate],false,make);
    const opened = route.opens[0];
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(395,shape === "no size decode" ? 3 : 2,shape === "no size denied" ? "403" : "");
    await waitForRepair(t,5000);
    if (shape === "no size denied" || shape === "no size decode") {
      assert.deepEqual(route.opens,[opened]);
      return;
    }
    assert.deepEqual(route.opens,[opened,opened]);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,395);
    await interrupt(396);
    assert.equal(route.opens.length,2);
  });
}

for (const n of [0,1]) test("a witnessed file gets one return after a sustained stall (" + n + ")", async t => {
  const watches = new Set();
  let now = Date.now();
  t.mock.method(Date,"now",() => now);
  t.mock.method(window,"setInterval",(watch,ms) => {
    if (ms === 1000) watches.add(watch);
    return watch;
  });
  t.mock.method(window,"clearInterval",watch => watches.delete(watch));
  const same = recoveryFile(n,"proxy mkv","old");
  const reads = await startRepair(t,n,"proxy mkv",() => [same]);
  const stall = async () => {
    video().currentTime = 600;
    video().dispatchEvent(new FakeEvent("timeupdate"));
    video().readyState = 2;
    for (let i = 0; i < 46; i++) {
      now += 1000;
      for (const poll of [...watches]) poll();
    }
    await flush();
  };
  await stall();
  assert.deepEqual(route.opens,[same.url,same.url]);
  video().dispatchEvent(new FakeEvent("loadedmetadata"));
  assert.equal(playing().currentTime,600);
  await stall();
  assert.equal(route.opens.length,2);
  assert.deepEqual(reads,[n]);
});

for (const action of ["hidden","expired","wrong mount","retry disabled","no position","no size"]) {
  test("a disconnected file rechecks the mounted selection (" + action + ")", async t => {
    const original = recoveryFile(1,"proxy mkv","old");
    if (action === "expired") original.url += "?expires=" + (Date.now() + 3000);
    if (action === "no size") delete original.behaviorHints.videoSize;
    await startRepair(t,1,"proxy mkv",() => [],false,() => original);
    const serve = route.read;
    route.read = (id,opts) => opts.refind
      ? [{transportUrl:"a",addonName:"A",streams:[],issue:"HTTP 503"}] : serve(id,opts);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const before = await interrupt(action === "no position" ? 0 : 480);
    if (action === "hidden") document.hidden = true;
    if (action === "wrong mount") before.currentSrc = "https://other.invalid/file.mp4";
    if (action === "retry disabled") {
      const { viewerLocal } = await import("./viewerLocal.ts");
      const { key } = viewerLocal("bad-source-auto-retry");
      localStorage.setItem(key,"false");
      t.after(() => localStorage.removeItem(key));
    }
    t.after(() => { document.hidden = false; });
    t.mock.timers.tick(5000);
    await flush();
    if (action === "hidden") {
      assert.deepEqual(route.opens,[original.url]);
      document.hidden = false;
      document.dispatchEvent(new FakeEvent("visibilitychange"));
      await flush();
    }
    assert.deepEqual(route.opens,action === "hidden" || action === "no size" ? [original.url,original.url] : [original.url]);
  });
}

for (const mode of ["network","decode","late error tick","autoplay off","countdown off","unavailable","no opening","waiting","story",
  "changed story","Stay","Retry","Play next","Back","keyboard","hidden","changed preference","stale row","retired detail",
  "stale metadata","other release first","access denied","page exit","pointer","stale link","changed source","offline",
  "still watching","outside window","no preload permission","lost preview"]) {
  test("an interrupted end uses only an already answered next file (" + mode + ")", async t => {
    let now = Date.now();
    t.mock.method(Date,"now",() => now);
    const watches = new Set();
    t.mock.method(window,"setInterval",(watch,ms) => {
      if (ms === 1000) watches.add(watch);
      return watch;
    });
    t.mock.method(window,"clearInterval",watch => watches.delete(watch));
    const tick = async seconds => {
      for (let i = 0; i < seconds; i++) {
        now += 1000;
        for (const watch of [...watches]) watch();
        await flush();
      }
    };
    const first = await start(t,row,mode === "still watching" ? {stillWatchingPrompt:true,stillWatchingAfterEpisodes:1} : {});
    const { viewerLocal } = await import("./viewerLocal.ts");
    const { key } = viewerLocal("up-next");
    const preferences = autoplay => localStorage.setItem(key,JSON.stringify({
      autoplay, title:true, description:true, artwork:true, countdown:mode !== "countdown off", compact:false,
    }));
    preferences(mode !== "autoplay off");
    route.progress = [];
    t.after(() => { document.hidden = false; delete route.progress; localStorage.removeItem(key); });
    const openings = [], reads = [];
    t.mock.method(globalThis,"fetch",async (url,request) => {
      openings.push([url,request.headers.Range]);
      if (mode === "unavailable") return new Response(null,{status:503});
      return new Response(new Uint8Array([1,2]),{status:206,
        headers:{"Content-Range":"bytes 0-1/1000000","Content-Length":"2"}});
    });
    const next = mode === "no preload permission" ? recoveryFile(2,"proxy mp4","old") : row(2,1);
    if (mode === "stale link") next.url += "?expires=" + (now + 9500);
    route.read = (id,opts) => {
      reads.push(id);
      const groups = [{transportUrl:"a",addonName:"A",streams:id === "tt7:1:2" ? [next] : (mode === "Retry" || mode === "lost preview") ? [row(1,4)] : []}];
      if (mode === "other release first") groups.unshift({transportUrl:"b",addonName:"B",streams:[row(2,9)]});
      return groups;
    };
    const story = () => { first.textTracks = [{kind:"chapters",mode:"hidden",
      cues:[{text:"Post-credits scene",startTime:1498,endTime:1499}]}]; };
    if (mode === "story") story();
    if (mode !== "no opening") first.buffered = {length:1,start:() => 0,end:() => 1500};
    first.currentTime = 1490;
    first.dispatchEvent(new FakeEvent("timeupdate"));
    await flush();
    if (mode === "waiting") first.dispatchEvent(new FakeEvent("waiting"));
    if (mode === "waiting") first.buffered = {length:0};
    await interrupt(mode === "outside window" ? 1489 : 1497,["network","access denied"].includes(mode) ? 2 : 3,
      mode === "access denied" ? "403 Forbidden" : "");
    const noOpening = ["no opening","no preload permission"].includes(mode);
    assert.deepEqual(openings,noOpening ? [] : [[next.url,"bytes=0-8388607"]]);
    if (mode === "outside window") {
      await tick(15);
      assert.equal(route.opens.length,1);
      return;
    }
    const count = reads.length;
    const time = host.querySelector("#up-next-time");
    assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
    const ready = !["autoplay off","countdown off","unavailable","no opening","waiting","story","access denied","no preload permission"].includes(mode);
    if (ready) {
      assert.equal(time.hidden,false);
      assert.equal(time.textContent,"10s");
      if (mode === "late error tick") first.dispatchEvent(new FakeEvent("timeupdate"));
      await tick(9);
      assert.equal(time.textContent,"1s");
    } else assert.equal(time.hidden,true);
    assert.deepEqual(route.progress,[]);
    assert.equal(route.opens.length,1);
    if (mode === "lost preview") {
      const stale = host.querySelector("#up-next-play");
      route.session.upNext.read = () => null;
      updateSettings({ audioLang:"en" });
      assert.equal(host.querySelector("#up-next").hidden,false);
      assert.equal(stale.hidden,true);
      assert.equal(host.querySelector("#up-next-source").hidden,true);
      assert.equal(host.querySelector("#up-next-title").textContent,"");
      assert.equal(host.querySelector("#up-next-art").getAttribute("src"),null);
      assert.equal(time.hidden,true);
      stale.click();
      await tick(2);
      assert.equal(route.opens.length,1);
      host.querySelector("#up-next-stay").click();
      await flush();
      assert.deepEqual(route.opens,[row(1,1).url,row(1,4).url]);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,1487);
      return;
    }
    if (mode === "Stay") host.querySelector("#up-next-cancel").click();
    if (mode === "Retry") host.querySelector("#up-next-stay").click();
    if (mode === "Play next") host.querySelector("#up-next-play").click();
    if (mode === "Back") player.close();
    if (mode === "keyboard") host.dispatchEvent(new FakeEvent("keydown",{key:"a",bubbles:true}));
    if (mode === "hidden") {
      document.hidden = true;
      document.dispatchEvent(new FakeEvent("visibilitychange"));
      document.hidden = false;
      document.dispatchEvent(new FakeEvent("visibilitychange"));
    }
    if (mode === "changed preference") preferences(false);
    if (mode === "stale row") next.url = row(2,2).url;
    if (mode === "retired detail") closeDetail();
    if (mode === "stale metadata") next.behaviorHints.videoSize++;
    if (mode === "pointer") host.dispatchEvent(new FakeEvent("pointerdown",{isPrimary:true,button:0,bubbles:true}));
    if (mode === "page exit") window.dispatchEvent(new Event("pagehide"));
    if (mode === "offline") window.dispatchEvent(new Event("offline"));
    if (mode === "changed source") first.currentSrc = "https://other.invalid/film.mp4";
    if (mode === "changed story") story();
    await tick(15);
    assert.deepEqual(route.progress,[],"a broken episode never gets completion credit");
    assert.equal(openings.length,noOpening ? 0 : 1);
    if (mode === "still watching") {
      assert.equal(route.opens.length,1);
      assert.equal(host.querySelector("#pl-still")?.hidden,false);
      host.querySelector("#pl-still-go").click();
      await flush();
      assert.deepEqual(route.opens,[row(1,1).url,next.url]);
      assert.deepEqual(route.progress,[]);
      return;
    }
    if (mode === "Retry") {
      assert.deepEqual(route.opens,[row(1,1).url,row(1,4).url]);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,1487);
    } else {
      assert.equal(reads.length,count,"no speculative lookup during the countdown");
      const advance = ["network","decode","late error tick","Play next","other release first"].includes(mode);
      assert.deepEqual(route.opens,advance ? [row(1,1).url,next.url] : [row(1,1).url]);
      if (!advance && mode !== "Back" && mode !== "retired detail") {
        assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
        assert.equal(time.hidden,true);
      }
    }
  });
}

for (const kind of ["decoder failure","spent return","stall"]) {
  test("a prepared third episode respects the current mount after " + kind, async t => {
    let now = Date.now();
    const watches = new Set(), openings = [];
    t.mock.method(Date,"now",() => now);
    t.mock.method(window,"setInterval",(watch,ms) => {
      if (ms === 1000) watches.add(watch);
      return watch;
    });
    t.mock.method(window,"clearInterval",watch => watches.delete(watch));
    t.mock.method(globalThis,"fetch",async url => {
      openings.push(url);
      return new Response(new Uint8Array([1,2]),{status:206,headers:{"Content-Range":"bytes 0-1/1000000"}});
    });
    const tick = async count => {
      for (let i = 0; i < count; i++) {
        now += 1000;
        for (const watch of [...watches]) watch();
        await flush();
      }
    };
    route.progress = [];
    t.after(() => { delete route.progress; });
    await start(t);
    route.read = id => [{transportUrl:"a",addonName:"A",streams:[row(+id.at(-1),1)]}];
    await next();
    const second = playing();
    second.buffered = {length:1,start:() => 0,end:() => second.duration};
    second.currentTime = 1497;
    second.dispatchEvent(new FakeEvent("timeupdate"));
    await flush();
    assert.deepEqual(openings,[row(3,1).url]);
    if (kind === "stall") {
      second.readyState = 2;
      await tick(46);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      const replacement = playing();
      replacement.readyState = 2;
      await tick(46);
    } else {
      await interrupt(1497,kind === "decoder failure" ? 3 : 2);
      if (kind === "spent return") {
        assert.notEqual(video(),second);
        await fail();
      }
    }
    assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
    assert.equal(host.querySelector("#up-next-time")?.hidden,kind !== "decoder failure");
    await tick(11);
    assert.deepEqual(route.progress,[]);
    assert.deepEqual(openings,[row(3,1).url]);
    assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url,row(kind === "decoder failure" ? 3 : 2,1).url]);
  });
}

for (const action of ["drawer", "jump", "Previous", "Next", "EOF", "Next sibling", "drawer sibling"]) {
  test("episode start uses the requested action and target (" + action + ")", async t => {
    const first = await start(t);
    route.saved = { "tt7:1:1":227, "tt7:1:2":417.5, "tt7:1:3":809 };
    t.after(() => { delete route.saved; });
    if (action === "EOF") {
      Object.assign(first, { currentTime:first.duration, ended:true });
      first.dispatchEvent(new FakeEvent("ended"));
    } else if (action === "jump") drawer(3);
    else if (action.startsWith("drawer")) drawer(2);
    else await next();
    await flush();
    if (action.endsWith("sibling")) await fail();
    if (action === "Previous") {
      playing();
      assert.equal(player.handlePlayerGamepad({ action:"previous" }), true);
      await flush();
    }
    const n = action === "Previous" ? 1 : action === "jump" ? 3 : 2;
    const v = video();
    assert.equal(v.src, row(n, action.endsWith("sibling") ? 2 : 1).url);
    v.seekable = { length:1, start:() => 0, end:() => v.duration };
    v.dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(v.currentTime,0,"wait for a playing picture");
    playing();
    assert.equal(v.currentTime, action === "EOF" || action.startsWith("Next") ? 0 : route.saved["tt7:1:" + n]);
  });
}

for (const mode of ["late duration", "late range", "early sample", "user zero", "user forward", "abandoned", "sibling", "changed source", "ignored seek", "late length", "user transport", "user before picture"]) {
  test("episode start protects a pending drawer resume (" + mode + ")", async t => {
    await start(t);
    route.saved = { "tt7:1:2":417.5 };
    route.progress = [];
    t.after(() => { delete route.saved; delete route.progress; });
    drawer(2);
    await flush();
    const v = video();
    let ready = ["early sample", "ignored seek"].includes(mode), at = 0;
    const accepted = [];
    Object.defineProperty(v, "currentTime", {
      get:() => at,
      set:value => {
        if (value === 417.5 && (!ready || mode === "ignored seek")) return;
        accepted.push(value);
        at = value;
      },
    });
    v.duration = mode === "late duration" ? NaN : mode === "late length" ? 12 : 1500;
    v.seekable = { length:1, start:() => 0, end:() => ready ? 1500 : 1 };
    v.dispatchEvent(new FakeEvent("loadedmetadata"));
    if (mode === "user before picture") host.querySelector("#pl-ff").click();
    playing();
    if (mode === "early sample") at = 0.5;
    if (mode === "user transport") {
      v.currentTime = 37;
      v.dispatchEvent(new FakeEvent("seeking"));
    } else if (mode === "user forward" || mode === "user zero") {
      host.querySelector(mode === "user zero" ? "#pl-rew" : "#pl-ff").click();
    } else if (mode !== "user before picture") {
      if (mode === "ignored seek") at = 10.344;
      else if (!ready) at = 1;
      v.dispatchEvent(new FakeEvent("timeupdate"));
      assert.deepEqual(route.progress, [], "an unconfirmed opening time cannot erase the saved position");
    }
    if (mode === "abandoned") player.close();
    if (mode === "sibling") await fail();
    if (mode === "changed source") v.currentSrc = "https://media.invalid/other.mp4";
    ready = true;
    if (mode === "early sample") at = 417.5;
    v.duration = 1500;
    for (const event of ["durationchange", "progress", "canplay", "seeked", "timeupdate"]) v.dispatchEvent(new FakeEvent(event));
    if (["abandoned", "sibling", "changed source", "ignored seek"].includes(mode)) {
      assert.deepEqual(accepted, []);
      assert.deepEqual(route.progress, []);
      if (mode === "sibling") {
        const replacement = video();
        assert.equal(replacement.src,row(2,2).url);
        replacement.seekable = v.seekable;
        replacement.dispatchEvent(new FakeEvent("loadedmetadata"));
        playing();
        assert.equal(replacement.currentTime,417.5);
      }
      return;
    }
    const expected = mode === "user zero" ? 0 : mode === "user transport" ? 37 : mode.startsWith("user") ? 10 : 417.5;
    assert.deepEqual(accepted, [expected], "one accepted seek, with no late jump");
    assert.deepEqual(route.progress, [[expected,1500]]);
  });
}

for (const action of ["Next", "drawer"]) {
  test("episode start adopts the prepared next element without losing the action (" + action + ")", async t => {
    const first = await start(t);
    const created = [];
    const make = document.createElement.bind(document);
    t.mock.method(document,"createElement",(...args) => {
      const element = make(...args);
      if (args[0] === "video") created.push(element);
      return element;
    });
    t.mock.method(globalThis,"fetch",async () => new Response(new Uint8Array([1,2]),{ status:206,
      headers:{ "Content-Range":"bytes 0-1/1000000", "Content-Length":"2" } }));
    route.saved = { "tt7:1:2":417.5 };
    t.after(() => { delete route.saved; });
    first.buffered = { length:1, start:() => 0, end:() => first.duration };
    first.currentTime = 1450;
    first.dispatchEvent(new FakeEvent("timeupdate"));
    await flush();
    const prepared = created.find(v => v.preload === "auto");
    assert.ok(prepared);
    prepared.seekable = { length:1, start:() => 0, end:() => prepared.duration };
    if (action === "drawer") drawer(2);
    else await next();
    await flush();
    assert.ok(video() === prepared);
    assert.equal(prepared.currentTime,0);
    playing();
    assert.equal(prepared.currentTime,action === "drawer" ? 417.5 : 0);
    assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
  });
}

for (const mode of ["duration correction", "no safe landing", "viewer override"]) {
  test("episode start holds a saved place in the last ten seconds until confirmed (" + mode + ")", async t => {
    await start(t);
    route.saved = { "tt7:1:2":1495 };
    route.progress = [];
    t.after(() => { delete route.saved; delete route.progress; });
    drawer(2);
    await flush();
    const v = video();
    v.seekable = { length:1, start:() => 0, end:() => v.duration };
    v.dispatchEvent(new FakeEvent("loadedmetadata"));
    playing();
    assert.equal(v.duration,1500);
    assert.equal(v.currentTime,0);
    v.dispatchEvent(new FakeEvent("timeupdate"));
    assert.deepEqual(route.progress, [], "the opening clock is not a landing at 1495");
    if (mode === "no safe landing") {
      v.currentTime = 16;
      v.dispatchEvent(new FakeEvent("timeupdate"));
      await flush();
      assert.equal(video(),v,"a functioning file is still watchable without the saved position");
      assert.deepEqual(route.progress,[]);
      return;
    }
    if (mode === "viewer override") host.querySelector("#pl-ff").click();
    v.duration = 1800;
    v.dispatchEvent(new FakeEvent("durationchange"));
    v.dispatchEvent(new FakeEvent("seeked"));
    v.dispatchEvent(new FakeEvent("timeupdate"));
    assert.deepEqual(route.progress,[[mode === "viewer override" ? 10 : 1495,1800]]);
  });
}

for (const action of ["drawer","Previous"]) for (const mode of ["short","no ranges","unknown duration","two copies","ignored seek","ended","forward","backward","gamepad","system","ignored manual"]) {
  test("an unreachable saved time keeps the live episode and its progress (" + action + ", " + mode + ")", async t => {
    const n = action === "drawer" ? 2 : 1;
    const serve = id => [{transportUrl:"a",addonName:"A",streams:(
      mode === "two copies" && +id.at(-1) === n ? [1,2] : [1]).map(i=>row(+id.at(-1),i))}];
    await start(t,row,{},undefined,false,playing,serve,n === 1 ? 2 : 1);
    route.saved = {["tt7:1:" + n]:575};
    route.progress = [];
    t.after(() => { delete route.saved; delete route.progress; });
    if (action === "drawer") drawer(n);
    else assert.equal(player.handlePlayerGamepad({action:"previous"}),true);
    await flush();
    const v = video();
    assert.equal(v?.src,row(n,1).url);
    let at = 0;
    if (mode === "ignored seek") Object.defineProperty(v,"currentTime",{ get:()=>at, set:value=>{ if(value!==575) at=value; } });
    v.duration = mode === "ended" ? 95 : mode === "unknown duration" ? NaN :
      ["no ranges","ignored seek"].includes(mode) ? 1500 : 540;
    v.seekable = {length:mode === "no ranges" ? 0 : 1,start:()=>0,end:()=>v.duration};
    v.dispatchEvent(new FakeEvent("loadedmetadata"));
    playing();
    for (const time of [1,14.9,15.2,20,46]) {
      v.currentTime = time;
      v.dispatchEvent(new FakeEvent("timeupdate"));
      await flush();
      assert.equal(video()?.src,row(n,1).url,"keep a valid playing file");
      assert.equal(video(),v);
      assert.deepEqual(route.progress,[],"never replace a saved time with an earlier opening clock");
    }
    v.seekable = {length:1,start:()=>0,end:()=>1500};
    v.dispatchEvent(new FakeEvent("progress"));
    assert.equal(v.currentTime,46,"no surprise late seek");
    if (["forward","backward","gamepad","system","ignored manual"].includes(mode)) {
      if (mode === "ignored manual") Object.defineProperty(v,"currentTime",{get:()=>46,set:()=>{}});
      if (mode === "gamepad") assert.equal(player.handlePlayerGamepad({action:"seekForward",multiplier:1}),true);
      else if (mode === "system") v.currentTime = 100;
      else host.querySelector(mode === "backward" ? "#pl-rew" : "#pl-ff").click();
      const expected = mode === "backward" ? 36 : mode === "system" ? 100 : 56;
      if (mode !== "ignored manual") {
        assert.equal(v.currentTime,expected);
        v.seeking = true;
        v.dispatchEvent(new FakeEvent("seeking"));
        v.dispatchEvent(new FakeEvent("timeupdate"));
        assert.deepEqual(route.progress,[]);
        v.seeking = false;
        v.dispatchEvent(new FakeEvent("seeked"));
      }
      v.dispatchEvent(new FakeEvent("timeupdate"));
      player.close();
      if (mode === "ignored manual") assert.deepEqual(route.progress,[]);
      else assert.deepEqual(route.progress.at(-1),[expected,540]);
    } else if (mode === "ended") {
      Object.assign(v,{ended:true,currentTime:95});
      v.dispatchEvent(new FakeEvent("ended"));
      await flush();
      assert.deepEqual(route.progress,[[95,95]]);
      assert.equal(video()?.src,row(n+1,1).url);
    } else if (mode === "no ranges") {
      v.currentTime=576;
      v.dispatchEvent(new FakeEvent("timeupdate"));
      assert.deepEqual(route.progress,[[576,1500]]);
    }
  });
}

async function waitForRepair(t, ms) {
  t.mock.timers.tick(ms);
  await flush();
}
function watchFileRepairs(t) {
  const ticks = new Set();
  t.mock.method(window,"setInterval",(cb,ms) => { if (ms === 1000) ticks.add(cb); return cb; });
  t.mock.method(window,"clearInterval",cb => ticks.delete(cb));
  return ms => {
    t.mock.timers.tick(ms);
    for (const poll of [...ticks]) poll();
  };
}

for (const n of [0,1,2]) for (const mode of ["answers","pause","Back","stale","expired","wrong mount","metadata","exhausted"]) {
  test("an unanswered file return spends only its remaining reads (" + n + ", " + mode + ")", async t => {
    updateSettings({audioLang:"en",preferredAudioOnly:true});
    const poll = watchFileRepairs(t);
    const same = recoveryFile(n,"direct mp4","old");
    if (mode === "expired") same.url += "?expires=" + (Date.now()+8000);
    const reads = await startRepair(t,n,"direct mp4",() => [same],false,i => i === n ? same : recoveryFile(i,"direct mp4","old"));
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const first = await interrupt(300,2,"HTTP 503");
    const hanging = video(), count = route.opens.length;
    assert.notEqual(hanging,first);
    Object.assign(hanging,{readyState:0,duration:NaN});
    route.progress = [];
    t.after(() => { delete route.progress; });
    poll(9999);
    assert.equal(video(),hanging);
    if (mode === "pause") hanging.pause();
    if (mode === "Back") player.close();
    if (mode === "stale") updateSettings({audioLang:"fr"});
    if (mode === "wrong mount") hanging.currentSrc = "https://other.invalid/file.mp4";
    if (mode === "metadata") hanging.readyState = 1;
    poll(1);
    await flush();
    if (mode === "pause") {
      poll(30000);
      assert.equal(video(),hanging);
      await hanging.play();
      poll(9999);
      assert.equal(video(),hanging);
      poll(1);
      await flush();
    } else if (!["answers","exhausted"].includes(mode)) {
      assert.equal(route.opens.length,count);
      return;
    }
    assert.equal(route.opens.length,count+1);
    assert.equal(video()?.src,same.url);
    if (mode === "exhausted") {
      for (let attempt=0; attempt<2; attempt++) {
        Object.assign(video(),{readyState:0,duration:NaN});
        poll(10000);
        await flush();
        assert.equal(route.opens.length,count+2);
      }
      poll(60000);
      await flush();
      assert.equal(route.opens.length,count+2);
      assert.deepEqual(route.progress,[]);
      if (n) assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
    } else {
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,300);
    }
    assert.deepEqual(reads,[n]);
  });
}

for (const n of [0,1,2]) for (const mode of ["another outage","no movement","only a seek","replay","forbidden","Back","stale"]) {
  test("successive brief file interruptions (" + n + ", " + mode + ")", async t => {
    updateSettings({audioLang:"en",preferredAudioOnly:true});
    const poll = watchFileRepairs(t);
    const same = recoveryFile(n,"proxy mp4","old");
    const reads = await startRepair(t,n,"proxy mp4",()=>[same]);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(300,2,"HTTP 503");
    // Eight seconds offline. Both the immediate and five-second returns fail.
    await interrupt(0,4,"HTTP 503");
    await waitForRepair(t,5000);
    await interrupt(0,4,"HTTP 503");
    await waitForRepair(t,10000);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    const live = playing();
    assert.equal(live.currentTime,300);
    if (mode === "replay" || mode === "only a seek") {
      live.dispatchEvent(new FakeEvent("seeking"));
      live.currentTime += mode === "replay" ? -25 : 50;
      live.dispatchEvent(new FakeEvent("seeked"));
    }
    for (let i=0; i<9; i++) {
      if (mode !== "no movement" && mode !== "only a seek") live.currentTime++;
      poll(1000);
    }
    const spot = live.currentTime;
    const before = route.opens.length;
    await interrupt(spot,2,mode === "forbidden" ? "HTTP 403" : "HTTP 503");
    if (mode === "Back") player.close();
    if (mode === "stale") updateSettings({audioLang:"fr"});
    await waitForRepair(t,14999);
    assert.equal(route.opens.length,before);
    await waitForRepair(t,1);
    assert.deepEqual(reads,[n]);
    if (mode !== "another outage") {
      assert.equal(route.opens.length,before);
      if (mode === "forbidden") {
        assert.equal(host.querySelector("#pl-retry-episode")?.textContent, n ? "Retry this episode" : "Retry this movie");
        assert.equal(player.isPlayerOpen(),true);
      }
      return;
    }
    assert.equal(route.opens.length,before+1);
    assert.equal(video().src,same.url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,spot);
    // A third outage starts after seven more seconds, and lasts fourteen.
    for (let i=0; i<7; i++) { video().currentTime++; poll(1000); }
    await interrupt(spot+7,2,"HTTP 503");
    await waitForRepair(t,15000);
    assert.equal(route.opens.length,before+2);
    await interrupt(0,4,"HTTP 503");
    await waitForRepair(t,60000);
    assert.equal(route.opens.length,before+2,"a failed return cannot feed its own retries");
    assert.deepEqual(reads,[n]);
    assert.equal(player.isPlayerOpen(),true);
    if (!n) {
      host.querySelector("#pl-retry-episode").click();
      await flush();
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,spot+7);
    } else assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
  });
}

for (const n of [0,1,2]) for (const mode of ["30s","66s","replayed","no progress"]) {
  test("the eighth separate outage slows down without another lookup (" + n + ", " + mode + ")", async t => {
    updateSettings({audioLang:"en"});
    const poll = watchFileRepairs(t);
    const same = recoveryFile(n,"proxy mp4","old");
    const reads = await startRepair(t,n,"proxy mp4",() => [same]);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    let spot = 300;
    for (let i=0; i<7; i++) {
      await interrupt(spot,2,"HTTP 503");
      if (i >= 5) await waitForRepair(t,i === 5 ? 5000 : 10000);
      const live = video();
      live.dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,spot);
      if (i === 6 && mode === "replayed") {
        live.dispatchEvent(new FakeEvent("seeking"));
        live.currentTime -= 40;
        live.dispatchEvent(new FakeEvent("seeked"));
      }
      for (let second=0; second<(mode === "66s" ? 66 : 30); second++) {
        if (i !== 6 || mode !== "no progress") live.currentTime++;
        poll(1000);
      }
      spot = live.currentTime;
    }
    const stopped = await interrupt(spot,2,"HTTP 503");
    const before = route.opens.length;
    await waitForRepair(t,29999);
    assert.equal(route.opens.length,before);
    await waitForRepair(t,1);
    assert.equal(reads.length,5);
    if (mode === "replayed" || mode === "no progress") {
      assert.equal(route.opens.length,before);
      return;
    }
    assert.notEqual(video(),stopped);
    assert.equal(video()?.src,same.url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,spot);
    await interrupt(spot,2,"HTTP 503");
    await waitForRepair(t,60000);
    assert.equal(route.opens.length,before+1,"one extra read cannot retry itself");
  });
}

for (const tail of ["e5" + "a".repeat(30), "6f1b2c3d-e509-4a6b-8c7d-9e0f1a2b3c4d", "?dl=1"]) {
  test("a single 18 second film outage keeps Retry at the witnessed time (" + tail + ")", async t => {
    updateSettings({audioLang:"en"});
    const source = () => {
      const row = recoveryFile(0,"direct mp4","old");
      row.url = tail.startsWith("?") ? row.url + tail : "https://media.invalid/download/" + tail;
      return row;
    };
    const reads = await startRepair(t,0,"direct mp4",() => [source()],false,source);
    const url = source().url;
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(300,2,"HTTP 503");
    for (const delay of [5000,10000,3000]) {
      Object.assign(video(),{readyState:0,duration:NaN});
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,delay);
    }
    assert.deepEqual(reads,[0]);
    assert.deepEqual(route.opens,[url,url,url,url]);
    assert.equal(player.isPlayerOpen(),true);
    assert.equal(host.querySelector("#pl-retry-sources")?.textContent,"Choose source");
    const button = host.querySelector("#pl-retry-episode");
    assert.equal(button?.textContent,"Retry this movie");
    button.click();
    await flush();
    assert.deepEqual(route.opens,[url,url,url,url,url]);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,300);
  });
}

for (const n of [0,1,2]) for (const delivery of ["direct mp4","proxy mkv"]) {
  for (const condition of ["unchanged","unavailable","masked","empty text","exhausted","denied","pause","Back","wrong mount","stale"]) {
    test("bounded file outage (" + n + ", " + delivery + ", " + condition + ")", async t => {
      updateSettings({audioLang:"en",preferredAudioOnly:true});
      const original = recoveryFile(n,delivery,"old");
      const reads = await startRepair(t,n,delivery,() => [original]);
      if (condition === "unavailable") {
        const serve = route.read;
        route.read = (id,opts) => opts.refind ? [{transportUrl:"a",addonName:"A",streams:[],issue:"HTTP 503"}] : serve(id,opts);
      }
      const before = route.opens.slice();
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      let first = await interrupt(300,2,"HTTP 503");
      if (condition !== "unavailable") {
        assert.deepEqual(route.opens,[...before,original.url],"one immediate read of the same verified address");
        before.push(original.url);
        first = await interrupt(0,4,condition === "empty text" ? "" : "HTTP 503");
      }
      await waitForRepair(t,4999);
      assert.deepEqual(route.opens,before,"the next read must wait for the server");
      assert.equal(video(),first);
      await waitForRepair(t,1);
      assert.deepEqual(route.opens,[...before,original.url]);
      if (condition !== "unchanged") {
        const second = video();
        Object.assign(second,{duration:NaN,readyState:0});
        await interrupt(0,4,condition === "empty text" ? "" : condition === "masked" ? "MEDIA_ELEMENT_ERROR: Format error" :
          condition === "denied" ? "HTTP 403" : "HTTP 503");
        if (condition === "exhausted" && n === 2) host.querySelector("#pl-rew").click();
        if (condition === "pause") second.dispatchEvent(new FakeEvent("pause"));
        if (condition === "Back") player.close();
        if (condition === "wrong mount") second.currentSrc = "https://other.invalid/file.mp4";
        if (condition === "stale") updateSettings({audioLang:"fr"});
        await waitForRepair(t,9999);
        assert.equal(route.opens.length,before.length+1);
        await waitForRepair(t,1);
        if (["Back","wrong mount","denied","stale","pause"].includes(condition)) {
          assert.equal(route.opens.length,before.length+1);
          if (condition !== "pause") return;
          await second.play();
          await flush();
        }
        assert.deepEqual(route.opens,[...before,original.url,original.url]);
        if (condition === "exhausted") {
          await interrupt(0,4,"HTTP 503");
          await waitForRepair(t,60000);
          assert.equal(route.opens.length,before.length+2);
          assert.equal(player.isPlayerOpen(),true);
          if (!n) {
            const retry=host.querySelector("#pl-retry-episode");
            assert.equal(retry?.textContent,"Retry this movie");
            retry.click();
            await flush();
            assert.equal(route.opens.length,before.length+3);
            assert.equal(video().src,original.url);
            video().dispatchEvent(new FakeEvent("loadedmetadata"));
            assert.equal(playing().currentTime,300);
          } else {
            assert.equal(host.querySelector("#up-next")?.hidden,false);
            assert.equal(host.querySelector("#up-next-stay")?.textContent,"Retry this episode");
            assert.equal(host.querySelector("#up-next-cancel")?.hidden,true);
            host.querySelector("#up-next-stay").click();
            await flush();
            assert.equal(route.opens.length,before.length+3);
            assert.equal(video().src,original.url);
            video().dispatchEvent(new FakeEvent("loadedmetadata"));
            assert.equal(playing().currentTime,n === 2 ? 280 : 290);
          }
          return;
        }
      }
      if (condition !== "unavailable") assert.deepEqual(reads,[n]);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,300);
    });
  }
}

for (const n of [0,1,2]) for (const mode of ["healthy","replay","only a seek","five outages","new window"]) {
  test("independent network breaks require real progress past the last break (" + n + ", " + mode + ")", async t => {
    const ticks = new Set();
    t.mock.method(window,"setInterval",(cb,ms) => { if (ms === 1000) ticks.add(cb); return cb; });
    t.mock.method(window,"clearInterval",cb => ticks.delete(cb));
    const same = recoveryFile(n,"proxy mp4","old");
    const reads = await startRepair(t,n,"proxy mp4",() => [same]);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const count = ["healthy","replay","only a seek"].includes(mode) ? 1 : 5;
    for (let i = 0; i < count; i++) {
      const spot = 300 + 26*i;
      const failed = await interrupt(spot,2,"HTTP 503");
      assert.equal(reads.length,i+1);
      assert.notEqual(video(),failed);
      const live = video();
      live.dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,spot);
      if (mode === "replay" || mode === "only a seek") {
        live.dispatchEvent(new FakeEvent("seeking"));
        live.currentTime += mode === "replay" ? -40 : 60;
        live.dispatchEvent(new FakeEvent("seeked"));
      }
      const span = mode === "new window" && i === count-1 ? 626 : 26;
      live.readyState = 4;
      for (let seconds=0; seconds<span; seconds++) {
        t.mock.timers.tick(1000);
        if (mode !== "only a seek") live.currentTime++;
        if (seconds+1 === span) live.dispatchEvent(new FakeEvent("timeupdate"));
        for (const poll of [...ticks]) poll();
      }
      assert.equal(video(),live);
    }
    const spot = video().currentTime;
    const stopped = await interrupt(spot,2,"HTTP 503");
    const renewed = mode === "healthy" || mode === "new window";
    assert.equal(reads.length,count + Number(renewed));
    if (!renewed) {
      assert.equal(video(),stopped,"one bad spot cannot loop through new lookups");
      await waitForRepair(t,5000);
    }
    assert.equal(video()?.src,same.url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,spot);
  });
}

for (const mode of ["normal","jump","end while seeking","jump back then end","seek cancelled","Back"]) {
  test("Continue Watching hands an actual end to the next local episode once (" + mode + ")", async t => {
    const first = listedCopy(1,1), second = listedCopy(2,1);
    await startCopies(t,1,[first],"Resume");
    const reads = [];
    route.read = id => {
      reads.push(id);
      return [{transportUrl:"a",addonName:"A",streams:[second]}];
    };
    const v = video();
    assert.equal(v.currentTime,120);
    if (mode === "jump back then end") {
      v.currentTime = 2;
      v.dispatchEvent(new FakeEvent("seeking"));
      v.dispatchEvent(new FakeEvent("seeked"));
    }
    v.currentTime = v.duration;
    v.seeking = !["normal","jump back then end"].includes(mode);
    if (v.seeking) v.dispatchEvent(new FakeEvent("seeking"));
    if (mode === "jump") {
      v.seeking = false;
      v.dispatchEvent(new FakeEvent("seeked"));
    }
    v.ended = true;
    v.dispatchEvent(new FakeEvent("timeupdate"));
    v.dispatchEvent(new FakeEvent("ended"));
    if (v.seeking) {
      await flush();
      assert.equal(video(),v,"a preload may run without replacing the live player");
      if (mode === "Back") player.close();
      if (mode === "seek cancelled") Object.assign(v,{currentTime:22,ended:false});
      v.seeking = false;
      v.dispatchEvent(new FakeEvent("seeked"));
    }
    await flush();
    if (mode === "Back" || mode === "seek cancelled") {
      assert.equal(route.opens.length,1);
      return;
    }
    assert.equal(video()?.src,second.url);
    v.dispatchEvent(new FakeEvent("ended"));
    await flush();
    assert.deepEqual(reads,["tt7:1:2"]);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,0);
  });
}

for (const from of ["Next","drawer","end"]) for (const reply of ["empty","503","timeout","recovered","Back","other audio","other provider","empty with wrong team"]) {
  test("a failed episode listing preserves the mounted player and retry (" + from + ", " + reply + ")", async t => {
    const unrelated = reply === "empty with wrong team";
    const rival = listedCopy(2,2);
    rival.behaviorHints.filename = rival.behaviorHints.filename.replace("-Crew.", "-Else.");
    rival.behaviorHints.bingeGroup = "other";
    rival.url = rival.url.replace("-Crew.", "-Else.");
    const noRows = reply === "empty" || unrelated;
    await startCopies(t,1,[listedCopy(1,1)],from === "Next" ? "Resume" : "Watch",
      unrelated ? [{transportUrl:"b",addonName:"Else",streams:[]}] : []);
    const first = video();
    const target = listedCopy(2,1);
    let reads = 0, ready = false;
    route.read = id => {
      assert.equal(id,"tt7:1:2");
      reads++;
      const success = ready || reads === 3 && reply === "recovered";
      return [{transportUrl:"a",addonName:"A",streams:success ? [target] : [],
        issue:success || noRows ? undefined : reply === "timeout" ? "Request timed out" : "HTTP 503"},
        ...(unrelated && !success ? [{transportUrl:"b",addonName:"Else",streams:[rival]}] : []),
        ...(reply === "other provider" && !success ? [{transportUrl:"unrelated",addonName:"Else",streams:[listedCopy(2,2)]}] : [])];
    };
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    if (from === "end") {
      first.currentTime = first.duration;
      first.ended = true;
      first.dispatchEvent(new FakeEvent("timeupdate"));
      first.dispatchEvent(new FakeEvent("ended"));
    } else if (from === "drawer") drawer(2);
    else await next();
    await flush();
    if (from === "end" && reply === "timeout") {
      assert.ok(!video(), "at EOF a timed-out listing must expose the next episode");
      assert.match(detail.textContent, /Episode 2/);
      assert.ok(detail.querySelector('[data-action="retry-provider"]'));
      await waitForRepair(t, 60_000);
      assert.equal(reads, 1, "no second countdown after a full provider timeout");
      ready = true;
      await handleDetailClick(detail.querySelector('[data-action="retry-provider"]'));
      await flush();
      assert.equal(reads, 2);
      assert.deepEqual(route.opens, [listedCopy(1,1).url]);
      await handleDetailClick(detail.querySelector('[data-action="play-best"]'));
      await flush();
      assert.equal(video()?.src, target.url);
      return;
    }
    if (from === "end" && unrelated) {
      assert.ok(!video());
      assert.match(detail.textContent,/Episode 2/);
      assert.ok(detail.querySelector('[data-action="play-stream"]'));
      assert.deepEqual(route.opens,[listedCopy(1,1).url]);
      return;
    }
    assert.equal(video(),first,"the working file must not disappear");
    if (reply === "Back") player.close();
    if (reply === "other audio") updateSettings({audioLang:"fr"});
    await waitForRepair(t,2400);
    if (reply === "Back" || reply === "other audio") {
      assert.equal(reads,2);
      assert.equal(route.opens.length,1);
      return;
    }
    if (reply !== "recovered") {
      assert.equal(video(),first);
      // A sole provider has already had the full deadline. Leave the player
      // mounted for a deliberate retry without another automatic 50 s wait.
      if (reply === "timeout") {
        await waitForRepair(t, 60_000);
        assert.equal(video(), first, "while the file still plays a deliberate retry stays in the player");
      }
      const expected = reply === "timeout" ? 1 : noRows ? 2 : 3;
      assert.equal(reads, expected);
      ready = true;
      await next();
      if (reply === "timeout") assert.equal(reads, 2, "only the viewer's retry makes the second request");
    }
    assert.equal(video()?.src,target.url);
    if (reply === "recovered") {
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,1500);
      assert.equal(video()?.src,target.url,"a fresh listing is valid for a local opening retry");
      assert.equal(reads,3);
    }
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    const live = playing();
    live.currentTime += 2;
    live.dispatchEvent(new FakeEvent("timeupdate"));
    assert.equal(live.paused,false);
    assert.deepEqual(route.opens,[listedCopy(1,1).url,target.url,...(reply === "recovered" ? [target.url] : [])]);
  });
}

function listedCopy(n, version, kind = "direct mp4") {
  const file = recoveryFile(n,kind,"copy"+version);
  file.url = file.url.replace(".V1.",".V"+version+".");
  file.behaviorHints.filename = file.behaviorHints.filename.replace(".V1.",".V"+version+".");
  return file;
}
async function openCopies(t, action, files) {
  if (action === "movie" || action === "Resume") {
    await startCopies(t,0,files,action === "Resume" ? "Resume opening" : "Watch opening");
  } else {
    await startCopies(t,1,[listedCopy(1,1)]);
    route.read = () => [{transportUrl:"a",addonName:"A",streams:files}];
    if (action === "end") {
      const first = video();
      first.currentTime = first.duration;
      first.ended = true;
      first.dispatchEvent(new FakeEvent("timeupdate"));
      first.dispatchEvent(new FakeEvent("ended"));
    } else if (action === "drawer") drawer(2);
    else await next();
    await flush();
  }
  assert.equal(video()?.src,files[0].url);
  t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
}

for (const [action,status,dead] of [["movie",503,404],["Next",503,404],["end",503,404],
    ["drawer",408,410],["Resume",425,404],["Next",429,410],["movie",0,404]]) {
  test("opening keeps a temporary refusal after a dead copy (" + [action,status,dead] + ")", async t => {
    const n = action === "movie" || action === "Resume" ? 0 : 2;
    const files = [listedCopy(n,1),listedCopy(n,2)];
    await openCopies(t,action,files);
    const initial = route.opens.length;
    await interrupt(0,action === "Resume" ? 2 : 4,status ? "HTTP "+status : "MEDIA_ELEMENT_ERROR: Format error");
    assert.equal(video()?.src,files[1].url);
    await interrupt(0,4,"HTTP "+dead);
    await waitForRepair(t,1499);
    assert.equal(route.opens.length,initial+1,"do not loop on the original");
    await waitForRepair(t,1);
    assert.equal(video()?.src,files[0].url);
    await interrupt(0,4,"HTTP 503");
    await waitForRepair(t,5000);
    assert.deepEqual(route.opens.slice(initial),[files[1].url,files[0].url,files[0].url]);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,action === "Resume" ? 120 : 0);
  });
}

for (const action of ["Next","end","drawer"]) {
  test("the final team is still part of an exhausted opening (" + action + ")", async t => {
    const first = listedCopy(2,1), last = listedCopy(2,2);
    last.url = last.url.replace("-Crew","-Other");
    last.behaviorHints.filename = last.behaviorHints.filename.replace("-Crew","-Other");
    await openCopies(t,action,[first,last]);
    for (const delay of [1500,5000,10000,0]) {
      assert.equal(video()?.src,first.url);
      await interrupt(0,4,"HTTP 503");
      if (delay) await waitForRepair(t,delay);
    }
    assert.equal(video()?.src,last.url);
    await interrupt(0,4,"HTTP 503");
    const attempts = route.opens.length;
    await waitForRepair(t,24000);
    assert.equal(route.opens.length,attempts);
    assert.ok(player.isPlayerOpen());
    const retry = host.querySelector("#pl-retry-episode");
    assert.equal(retry?.textContent,"Retry this episode");
    retry.click();
    await flush();
    assert.equal(route.opens.length,attempts + 1);
    assert.equal(playing().src,last.url);
  });
}

for (const n of [0,1,2]) {
  test("a running outage retains duration across unreadable copies (" + n + ")", async t => {
    const files = [1,2,3].map(i => listedCopy(n,i));
    await startCopies(t,n,files);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const create = document.createElement.bind(document);
    const blank = t.mock.method(document,"createElement",tag => {
      const node = create(tag);
      if (tag === "video") Object.assign(node,{readyState:0,duration:NaN});
      return node;
    });
    await interrupt(300,2,"HTTP 503");
    for (const delay of [0,5000,10000,25000]) {
      await interrupt(0,4,"HTTP 503");
      if (delay) await waitForRepair(t,delay);
    }
    assert.ok(player.isPlayerOpen());
    blank.mock.restore();
    const retry = host.querySelector(n === 1 ? "#up-next-stay" : "#pl-retry-episode");
    assert.equal(retry?.textContent,n ? "Retry this episode" : "Retry this movie");
    retry.click();
    await flush();
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,n === 1 ? 290 : 300);
  });
}

for (const action of ["Next","end","drawer"]) for (const outage of [3,6,14,28]) {
  test("a running episode waits for the watched team · " + [action,outage], async t => {
    const first = listedCopy(2,1), other = listedCopy(2,2);
    other.url = other.url.replace("-Crew","-Other");
    other.behaviorHints.filename = other.behaviorHints.filename.replace("-Crew","-Other");
    await openCopies(t,action,[first,other]);
    playing();
    const started = Date.now();
    const recover = async () => {
      await interrupt(45,2,"HTTP 503");
      const result = [];
      for (let i=0;i<40;i++) {
        const attempt = video();
        if (!attempt) break;
        if (attempt.src && !attempt.error) {
          result.push([Math.round((Date.now()-started)/1000), attempt.src === first.url ? "watched" : "other"]);
          if (Date.now() >= started + 1000*outage) break;
          await interrupt(0,4,"HTTP 503");
        }
        await waitForRepair(t,1000);
      }
      return result;
    };
    const tried = await recover();
    assert.deepEqual(tried.slice(0, outage > 5 ? 2 : 1), outage > 5 ? [[5,"watched"],[15,"watched"]] : [[5,"watched"]]);
    assert.ok(player.isPlayerOpen());
    assert.ok(tried.some(([s]) => s >= outage));
    assert.ok(tried.every(([s,team]) => team === "watched" || s>=15), "do not leave a working team after a brief outage");
    assert.equal(video().src,first.url);
    if (outage === 28) {
      assert.ok(tried.some(([,team]) => team === "other"), "try a sibling while the file is unreachable");
      assert.equal(tried.at(-1)[1],"watched");
    }
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,45);
  });
}

for (const copies of [1,2]) for (const temporary of ["HTTP 503","MEDIA_ELEMENT_ERROR: Format error"]) {
  test("opening exhausts the watched team before the next one (" + [copies,temporary] + ")", async t => {
    const files = [listedCopy(2,1),listedCopy(2,2)].slice(0,copies);
    const other = listedCopy(2,3);
    other.url = other.url.replace("-Crew","-Other");
    other.behaviorHints.filename = other.behaviorHints.filename.replace("-Crew","-Other");
    await openCopies(t,"Next",[...files,other]);
    const expected = [route.opens[0]];
    for (const delay of [1500,5000,10000,0]) {
      for (const file of files) {
        expected.push(file.url);
        assert.deepEqual(route.opens,expected);
        await interrupt(0,4,temporary);
      }
      if (delay) {
        await waitForRepair(t,delay-1);
        assert.deepEqual(route.opens,expected,"stay with the watched team during its wait");
        await waitForRepair(t,1);
      }
    }
    assert.deepEqual(route.opens,[...expected,other.url],"the next admitted team remains reachable");
    assert.equal(playing().src,other.url);
  });
}

for (const mode of ["Back","viewer","403","skip"]) {
  test("opening retains control of the retry round (" + mode + ")", async t => {
    const files = [listedCopy(2,1),listedCopy(2,2)];
    await openCopies(t,"Next",files);
    await interrupt(0,4,"HTTP 503");
    await interrupt(0,4,mode === "403" ? "HTTP 403" : "HTTP 404");
    const count = route.opens.length;
    if (mode === "Back") player.close();
    if (mode === "viewer") {
      const owner = route.viewer;
      t.after(() => { route.viewer = owner; });
      route.viewer = "replacement";
    }
    if (mode === "skip") host.querySelector("#pl-ff").click();
    await waitForRepair(t,30000);
    if (mode === "skip") {
      assert.equal(video()?.src,files[0].url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,10);
    } else assert.equal(route.opens.length,count);
  });
}

for (const failure of ["no response","missing","throttled"]) {
  test("opening removes only confirmed dead addresses between rounds (" + failure + ")", async t => {
    const tick = watchFileRepairs(t);
    const files = [listedCopy(2,1),listedCopy(2,2)];
    await openCopies(t,"Next",files);
    const [a,b] = files.map(file => file.url);
    if (failure === "no response") {
      Object.assign(video(),{readyState:0,duration:NaN});
      tick(44000);
      await flush();
      assert.equal(video()?.src,a);
      tick(1100);
      await flush();
    } else await interrupt(0,4,"HTTP 503");
    assert.equal(video()?.src,b);
    await interrupt(0,4,"HTTP 503");
    host.querySelector("#pl-ff").click();
    await waitForRepair(t,1500);
    assert.equal(video()?.src,a);
    await interrupt(0,4,failure === "throttled" ? "HTTP 429" : "HTTP 404");
    assert.equal(video()?.src,b);
    await interrupt(0,4,"HTTP 503");
    await waitForRepair(t,5000);
    if (failure === "throttled") {
      assert.equal(video()?.src,a);
      await interrupt(0,4,"HTTP 410");
    }
    assert.deepEqual(route.opens.slice(1),[a,b,a,b,...(failure === "throttled" ? [a] : []),b]);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,10,"the viewer's skip follows the remaining copies");
  });
}

for (const action of ["Next", "end", "drawer"]) {
  test("one refused opening gives the watched team another chance before changing teams (" + action + ")", async t => {
    const match = listedCopy(2, 1);
    const other = listedCopy(2, 2);
    other.url = other.url.replace("-Crew.", "-Else.");
    other.behaviorHints.filename = other.behaviorHints.filename.replace("-Crew.", "-Else.");
    await startCopies(t, 1, [listedCopy(1, 1)], "Watch", [], "Harbour", {preferredAudioOnly:false});
    route.read = () => [{transportUrl:"a", addonName:"A", streams:[match, other]}];
    if (action === "end") reachEnd(video());
    else if (action === "drawer") drawer(2);
    else await next();
    await flush();
    assert.equal(video().src, match.url);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(0, 4, "MEDIA_ELEMENT_ERROR: Format error");
    await waitForRepair(t, 1500);
    assert.deepEqual(route.opens, [listedCopy(1, 1).url, match.url, match.url]);
  });
}

test("retry a drawer selection that never showed a picture at the original saved position", async t => {
  route.saved = {"tt7:1:2":150};
  route.progress = [];
  t.after(() => { delete route.saved; delete route.progress; });
  await startCopies(t, 1, [listedCopy(1, 1)]);
  const second = listedCopy(2, 1);
  route.read = () => [{transportUrl:"a", addonName:"A", streams:[second]}];
  drawer(2);
  await flush();
  t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
  for (const wait of [1500, 5000, 10000, 0]) {
    assert.equal(video()?.src, second.url);
    await interrupt(0, 4, "MEDIA_ELEMENT_ERROR: Format error");
    if (wait) await waitForRepair(t, wait);
  }
  const retry = host.querySelector("#pl-retry-episode");
  assert.equal(retry?.textContent, "Retry this episode");
  const stopped = video();
  retry.click();
  await flush();
  assert.notEqual(video(), stopped);
  video().dispatchEvent(new FakeEvent("loadedmetadata"));
  assert.equal(playing().currentTime, 150);
});

for (const action of ["Watch movie","Watch","Resume movie","Resume","Next","end","drawer"]) {
  test("one transient refusal during opening never loses the requested file (" + action + ")", async t => {
    const episode = action.endsWith(" movie") ? 0 : ["Watch","Resume"].includes(action) ? 1 : 2;
    const file = listedCopy(episode,1);
    const resume = action.startsWith("Resume");
    if (episode === 2) {
      await startCopies(t,1,[listedCopy(1,1)]);
      route.read = () => [{transportUrl:"a",addonName:"A",streams:[file]}];
      if (action === "end") {
        const first = video();
        first.currentTime = first.duration;
        first.ended = true;
        first.dispatchEvent(new FakeEvent("timeupdate"));
        first.dispatchEvent(new FakeEvent("ended"));
      } else if (action === "drawer") drawer(2);
      else await next();
      await flush();
    } else await startCopies(t,episode,[file],resume ? "Resume opening" : "Watch opening");
    assert.equal(video()?.src,file.url);
    const old = video();
    if (resume) {
      old.dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(old.currentTime,120);
      old.seeking = true;
      old.dispatchEvent(new FakeEvent("seeking"));
    } else Object.assign(old,{duration:NaN,readyState:0});
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(resume ? 120 : 0, resume ? 2 : 4, resume ? "HTTP 503" : "");
    await waitForRepair(t,2000);
    const live = video();
    assert.notEqual(live,old);
    assert.equal(live?.src,file.url,"retry only the requested file");
    live.dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,resume ? 120 : 0);
    live.currentTime += 2;
    live.dispatchEvent(new FakeEvent("timeupdate"));
    assert.equal(video(),live);
    assert.equal(live.paused,false);
    assert.equal(live.currentTime,resume ? 122 : 2);
  });
}

for (const n of [0,1]) for (const count of [1,3]) for (const stage of ["first request","saved range"]) {
  test("title Resume keeps its saved spot across a refused " + stage + " (" + n + ", " + count + ")", async t => {
    const files = [1,2,3].slice(0,count).map(i => listedCopy(n,i));
    route.saved = {tt9:150,"tt7:1:1":150,tt7:415,"tt7:1:2":310};
    route.progress = [];
    t.after(() => { delete route.saved; delete route.progress; });
    // The title page uses local progress, without the Home card's explicit start.
    await startCopies(t,n,files,"Watch opening");
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const first = video();
    if (stage === "saved range") {
      first.dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(first.currentTime,150);
      first.seeking = true;
      first.dispatchEvent(new FakeEvent("seeking"));
    } else Object.assign(first,{readyState:0,duration:NaN});
    for (const file of files) {
      assert.equal(video()?.src,file.url,"try admitted copies first");
      await interrupt(0,video() === first && first.seeking ? 2 : 4,"HTTP 503");
    }
    await waitForRepair(t,1500);
    assert.equal(video()?.src,files[0].url);
    await interrupt(0,4,"HTTP 503");
    await waitForRepair(t,5000);
    assert.deepEqual(route.progress,[],"no opening zero can erase a saved place");
    const live = video();
    live.dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,150);
    live.currentTime = 160;
    live.dispatchEvent(new FakeEvent("timeupdate"));
    assert.deepEqual(route.progress,[[160,1500]]);
  });
}

for (const n of [0,1]) for (const count of [1,2]) {
  test("a stale local Resume beyond the recovered file opens at zero (" + n + ", " + count + ")", async t => {
    const files = [1,2].slice(0,count).map(i => listedCopy(n,i));
    route.saved = {tt9:500,"tt7:1:1":500};
    route.progress = [];
    t.after(() => { delete route.saved; delete route.progress; });
    await startCopies(t,n,files,"Watch opening");
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    Object.assign(video(),{readyState:0,duration:NaN});
    await interrupt(0,4,"HTTP 503");
    if (count === 1) {
      await waitForRepair(t,1500);
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,5000);
    }
    const live = video();
    assert.equal(live?.src,files.at(-1).url);
    live.duration = 260;
    live.dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(video(),live,"a stale saved clock is not a decoder failure");
    assert.equal(playing().currentTime,0);
    live.currentTime = 12;
    live.dispatchEvent(new FakeEvent("timeupdate"));
    assert.deepEqual(route.progress,[],"do not overwrite the older spot just for starting");
  });
}

for (const during of ["open","playing","playing HTTP","open and seek","valid resume"]) {
  test("a saved drawer spot survives a shorter episode and a refusal (" + during + ")", async t => {
    const first = listedCopy(1,1), second = listedCopy(2,1);
    route.saved = {"tt7:1:2":during === "valid resume" ? 150 : 575};
    route.progress = [];
    t.after(() => { delete route.saved; delete route.progress; });
    await startCopies(t,1,[first]);
    route.read = () => [{transportUrl:"a",addonName:"A",streams:[second]}];
    drawer(2);
    await flush();
    const old = video();
    assert.equal(old.src,second.url);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const running = during.startsWith("playing");
    if (running) {
      Object.assign(old,{duration:260,readyState:3});
      old.dispatchEvent(new FakeEvent("loadedmetadata"));
      playing();
      old.currentTime = 6;
      old.dispatchEvent(new FakeEvent("timeupdate"));
    } else Object.assign(old,{duration:NaN,readyState:0});
    await interrupt(running ? 6 : 0,during === "playing" ? 2 : 4,"HTTP 503");
    if (during === "open and seek") {
      host.querySelector("#pl-ff").click();
    }
    await waitForRepair(t,running ? 5000 : 1500);
    const live = video();
    assert.notEqual(live,old);
    assert.equal(live?.src,second.url);
    live.duration = 260;
    live.dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(video(),live,"keep the recovered episode");
    const wanted = {"playing":6,"playing HTTP":6,"open":0,"valid resume":150,"open and seek":259.75}[during];
    assert.equal(playing().currentTime,wanted);
    if (during === "open" || running) {
      const before = route.progress.length;
      live.currentTime = 17;
      live.dispatchEvent(new FakeEvent("timeupdate"));
      assert.equal(route.progress.length,before,"protect the spot on a shorter version");
    }
  });
}

for (const mode of ["Next","later wait","drawer","rewind","short file","unrequested clock"]) {
  test("skips during an opening wait use the requested start (" + mode + ")", async t => {
    const first = listedCopy(1,1), second = listedCopy(2,1);
    route.saved = {"tt7:1:2":150};
    t.after(() => { delete route.saved; });
    await startCopies(t,1,[first]);
    route.read = () => [{transportUrl:"a",addonName:"A",streams:[second]}];
    if (mode === "drawer") { drawer(2); await flush(); }
    else await next();
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    for (const delay of [1500,5000]) {
      const old = video();
      assert.equal(old.src,second.url);
      Object.assign(old,{duration:NaN,readyState:0});
      await interrupt(0,4,"HTTP 503");
      if (delay === (mode === "later wait" ? 5000 : 1500)) {
        if (mode === "unrequested clock") {
          old.currentTime = 95;
          old.dispatchEvent(new FakeEvent("seeked"));
        } else {
          host.querySelector("#pl-ff").click();
          if (mode !== "drawer") host.querySelector(mode === "rewind" ? "#pl-rew" : "#pl-ff").click();
          assert.equal(old.currentTime,0,"a failed element cannot seek");
        }
      }
      await waitForRepair(t,delay);
      assert.notEqual(video(),old);
    }
    if (mode === "short file") video().duration = 18;
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    const expected = {"drawer":160,"rewind":0,"short file":17.75,"unrequested clock":0};
    assert.equal(playing().currentTime,expected[mode] ?? 20);
  });
}

for (const stage of ["opening","running"]) for (const action of ["hold","twice","system keys"]) {
  test("pause and resume during a file recovery wait (" + stage + ", " + action + ")", async t => {
    const handlers = new Map();
    if (action === "system keys") {
      const original = Object.getOwnPropertyDescriptor(navigator,"mediaSession");
      Object.defineProperty(navigator,"mediaSession",{configurable:true,value:{
        setActionHandler(key,fn) { handlers.set(key,fn); },
      }});
      t.after(() => {
        if (original) Object.defineProperty(navigator,"mediaSession",original);
        else delete navigator.mediaSession;
      });
    }
    const opening = stage === "opening";
    if (opening) await startCopies(t,1,[listedCopy(1,1)],"Watch opening");
    else await startRepair(t,1,"direct mp4",() => [recoveryFile(1,"direct mp4","old")]);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    if (!opening) await interrupt(300,2,"HTTP 503");
    Object.assign(video(),{duration:NaN,readyState:0});
    const stopped = await interrupt(0,4,"HTTP 503");
    const label = () => host.querySelector("#pl-play").getAttribute("aria-label").split(" ")[0];
    const key = () => host.dispatchEvent(new FakeEvent("keydown",{key:"k",code:"KeyK",bubbles:true}));
    assert.equal(label(),"Pause");
    const systemPause = handlers.get("pause");
    if (action === "system keys") { systemPause(); systemPause(); }
    else key();
    assert.equal(label(),"Play");
    if (action === "twice") { key(); assert.equal(label(),"Pause"); }
    await waitForRepair(t,opening ? 1500 : 5000);
    if (action !== "twice") {
      assert.equal(video(),stopped,"the reply stays on hold until Play");
      if (action === "system keys") handlers.get("play")();
      else host.querySelector("#pl-bigplay").click();
      await flush();
    }
    assert.notEqual(video(),stopped);
    if (action === "system keys") {
      assert.equal(handlers.get("pause"),null);
      assert.equal(handlers.get("play"),null);
      systemPause();
    }
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,opening ? 0 : 300);
    assert.equal(video().paused,false);
  });
}

for (const mode of ["fresh","skip","pause","Back","stale","new choice","wrong mount","denied","refound",
  "other file","other provider","ambiguous","expired","outage","same","manual retry"]) {
  test("the final Next opening checks for one exact renewal (" + mode + ")", async t => {
    const first = listedCopy(1,1), second = listedCopy(2,1);
    const fresh = recoveryFile(2,"direct mp4","renewed");
    if (mode === "other file") fresh.behaviorHints.videoSize++;
    if (mode === "expired") fresh.url += "?expires=" + (Date.now()-1000);
    await startCopies(t,1,[first]);
    let release, reads = 0, initial = 0;
    route.read = (id,opts) => {
      if (id.endsWith(":1")) return [{transportUrl:"a",addonName:"A",streams:[first]}];
      if (mode === "refound" && !initial++) return [{transportUrl:"a",addonName:"A",streams:[]}];
      if (!opts.refind || mode === "refound") {
        if (opts.refind) reads++;
        return [{transportUrl:"a",addonName:"A",streams:[second]}];
      }
      reads++;
      const reply = {transportUrl:mode === "other provider" ? "b" : "a",addonName:"A",
        streams:mode === "ambiguous" ? [fresh,{...fresh,url:fresh.url+"?sig=other"}] : [mode === "same" ? second : fresh]};
      if (mode === "outage") Object.assign(reply,{streams:[],issue:"HTTP 503"});
      return new Promise(resolve => { release = () => resolve([reply]); });
    };
    await next();
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    route.progress = [];
    t.after(() => { delete route.progress; });
    for (const delay of [1500,5000]) {
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,delay);
    }
    const stopped = await interrupt(0,4,"HTTP 503");
    await waitForRepair(t,9999);
    assert.equal(reads,Number(mode === "refound"));
    await waitForRepair(t,1);
    assert.equal(reads,1);
    if (mode !== "refound") {
      assert.equal(video(),stopped);
      if (mode === "Back") player.close();
      if (mode === "stale") updateSettings({audioLang:"fr"});
      if (mode === "new choice") { drawer(1); await flush(); }
      if (mode === "wrong mount") stopped.currentSrc = "https://other.invalid/file.mp4";
      if (mode === "denied") stopped.error = {code:2,message:"HTTP 403"};
      if (mode === "skip") host.querySelector("#pl-ff").click();
      if (mode === "pause") host.querySelector("#pl-play").click();
      release();
      await flush();
      if (["Back","stale","new choice","wrong mount","denied"].includes(mode)) {
        assert.equal(route.opens.filter(url => url !== first.url).length,3);
        if (mode === "new choice") assert.equal(video()?.src,first.url);
        return;
      }
      if (mode === "pause") {
        assert.equal(video(),stopped);
        host.querySelector("#pl-play").click();
        await flush();
      }
    }
    const renewed = ["fresh","skip","pause","manual retry"].includes(mode);
    const target = renewed ? fresh.url : second.url;
    assert.deepEqual(route.opens,[first.url,second.url,second.url,second.url,target]);
    assert.deepEqual(route.progress,[]);
    if (mode === "manual retry") {
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,60000);
      assert.equal(route.opens.length,5);
      host.querySelector("#pl-retry-episode").click();
      await flush();
      assert.equal(route.opens.length,6);
      assert.equal(video()?.src,target);
    }
    assert.equal(reads,1);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,mode === "skip" ? 10 : 0);
  });
}

for (const mode of ["recover","exhaust","exhaust Back","exhaust stale","exhaust twice","exhaust sources","exhaust offline","Back","offline","stale","pause","new choice"]) {
  test("Next survives a twelve second opening outage (" + mode + ")", async t => {
    const first = listedCopy(1,1), second = listedCopy(2,1);
    route.saved = {"tt7:1:2":450};
    t.after(() => { delete route.saved; });
    await startCopies(t,1,[first]);
    route.read = id => [{transportUrl:"a",addonName:"A",streams:[id.endsWith(":2") ? second : first]}];
    await next();
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    for (const delay of [1500,5000]) {
      assert.equal(video()?.src,second.url);
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,delay);
    }
    const stopped = await interrupt(0,4,"HTTP 503");
    assert.ok(video() === stopped);
    if (mode === "Back") player.close();
    if (mode === "stale") updateSettings({audioLang:"fr"});
    if (mode === "pause") stopped.dispatchEvent(new FakeEvent("pause"));
    if (mode === "new choice") { drawer(1); await flush(); }
    if (mode === "offline") {
      const original = Object.getOwnPropertyDescriptor(globalThis,"navigator");
      Object.defineProperty(globalThis,"navigator",{value:{onLine:false},configurable:true});
      t.after(() => Object.defineProperty(globalThis,"navigator",original));
      window.dispatchEvent(new Event("offline"));
    }
    await waitForRepair(t,9999);
    assert.equal(route.opens.filter(url => url === second.url).length,3);
    await waitForRepair(t,1);
    if (["Back","stale","new choice"].includes(mode)) {
      assert.equal(route.opens.filter(url => url === second.url).length,3);
      if (mode === "new choice") assert.equal(video()?.src,first.url);
      return;
    }
    if (mode === "offline" || mode === "pause") {
      assert.ok(video() === stopped);
      if (mode === "offline") { navigator.onLine = true; window.dispatchEvent(new Event("online")); }
      else await stopped.play();
      await flush();
    }
    assert.deepEqual(route.opens,[first.url,...Array(4).fill(second.url)]);
    if (mode.startsWith("exhaust")) {
      const last = await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,60000);
      assert.equal(route.opens.length,5,"no new automatic retry budget");
      assert.equal(player.isPlayerOpen(),true);
      assert.equal(video(),last);
      const retry = host.querySelector("#pl-retry-episode");
      assert.equal(retry?.textContent,"Retry this episode");
      if (mode === "exhaust sources") {
        host.querySelector("#pl-retry-sources").click();
        await flush();
        assert.equal(player.isPlayerOpen(),false);
        assert.ok(detail.querySelector('[data-action="play-stream"]'));
        assert.equal(route.opens.length,5);
        return;
      }
      if (mode === "exhaust offline") {
        const original = Object.getOwnPropertyDescriptor(globalThis,"navigator");
        Object.defineProperty(globalThis,"navigator",{value:{onLine:false},configurable:true});
        t.after(() => Object.defineProperty(globalThis,"navigator",original));
        window.dispatchEvent(new Event("offline"));
        retry.click();
        assert.equal(route.opens.length,5);
        navigator.onLine = true;
        window.dispatchEvent(new Event("online"));
        await flush();
        assert.equal(route.opens.length,5);
      }
      if (mode === "exhaust Back") player.close();
      if (mode === "exhaust stale") updateSettings({audioLang:"fr"});
      retry.click();
      retry.click();
      await flush();
      if (mode === "exhaust Back" || mode === "exhaust stale") {
        assert.equal(route.opens.length,5);
        return;
      }
      assert.deepEqual(route.opens,[first.url,...Array(5).fill(second.url)]);
      if (mode === "exhaust twice") {
        await interrupt(0,4,"HTTP 503");
        await waitForRepair(t,60000);
        assert.equal(route.opens.length,6);
        assert.equal(host.querySelector("#pl-retry-episode")?.textContent,"Retry this episode");
        return;
      }
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,0);
    } else {
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,0,"Next does not inherit a saved place");
    }
  });
}

for (const mode of ["restore","Back","wrong address","denied","abort","replacement"]) {
  test("file failure during an episode list outage (" + mode + ")", async t => {
    const first = listedCopy(1,1), second = listedCopy(2,1);
    await startCopies(t,1,[first]);
    const old = video(), reads = [];
    let count = 0;
    route.read = id => {
      reads.push(id);
      const streams = id.endsWith(":2") && mode === "replacement" && ++count === 3 ? [second] : [];
      return [{transportUrl:"a",addonName:"A",streams,issue:streams.length ? undefined : "HTTP 503"}];
    };
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    drawer(2);
    await flush();
    await interrupt(271,mode === "abort" ? 1 : 2,mode === "denied" ? "HTTP 403" : "HTTP 503");
    if (mode === "wrong address") old.currentSrc = "https://other.invalid/file.mp4";
    if (mode === "Back") player.close();
    await waitForRepair(t,1500);
    await waitForRepair(t,5000);
    if (mode !== "restore") {
      assert.deepEqual(route.opens,mode === "replacement" ? [first.url,second.url] : [first.url]);
      assert.equal(reads.includes("tt7:1:1"),false);
      return;
    }
    // No expired repair can restart E1 while the deliberate E2 pick still has retries.
    assert.equal(reads.includes("tt7:1:1"),false);
    assert.deepEqual(route.opens,[first.url]);
    // Each new list may itself need one delayed read of the witnessed provider.
    for (const delay of [1500,15000,1500,30000]) {
      await waitForRepair(t,delay);
      assert.deepEqual(route.opens,[first.url]);
    }
    await waitForRepair(t,1500);
    assert.ok(reads.length >= 4);
    assert.ok(reads.slice(0,-1).every(id => id === "tt7:1:2"));
    assert.equal(reads.at(-1),"tt7:1:1");
    // The original provider also returned 503. Its first reconnect waits five seconds.
    await waitForRepair(t,5000);
    assert.deepEqual(route.opens,[first.url,first.url]);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,271);
  });
}

async function startCopies(t, n, files, action = "Watch", others = [], name = "Harbour", settings = {}) {
  route.quality = "";
  route.opens = [];
  resetBingeStreak();
  updateSettings({ audioLang:"en", preferredAudioOnly:true, onlineSkipSuggestions:false, stillWatchingPrompt:false, ...settings });
  route.providers = [{transportUrl:"a",manifest:{id:"a",name:"A",resources:["stream"]}}];
  for (const {transportUrl,addonName} of others) if (!route.providers.some(provider => provider.transportUrl === transportUrl)) {
    route.providers.push({transportUrl,manifest:{id:transportUrl,name:addonName,resources:["stream"]}});
  }
  const id = n ? "tt7" : "tt9", type = n ? "series" : "movie";
  route.meta = {id,type,name,releaseInfo:"2026",...(n && {videos:[1,2].map(i =>
    ({id:"tt7:1:"+i,season:1,episode:i,title:"Episode "+i}))})};
  route.read = (target,opts) => [{transportUrl:"a",addonName:"A",
    streams:n===2 && target.endsWith(":1") ? [listedCopy(1,1)] : files},...(opts.refind ? [] : others)];
  const oldLocation = globalThis.location;
  t.after(() => {
    player.close();
    closeDetail();
    delete route.providers;
    if (oldLocation) globalThis.location = oldLocation;
    else delete globalThis.location;
  });
  if (action.startsWith("Resume")) {
    const { hashFor } = await import("./router.ts");
    globalThis.location = { hash:hashFor({name:"detail",type,id}) };
    const entry = { id,type,resumeId:n ? "tt7:1:1" : id, position:120,duration:1500,updatedAt:Date.now() };
    await openDetail(detail,route.providers,type,id,null,undefined,undefined,undefined,{entry,current:()=>true});
    await flush();
    assert.equal(video()?.src,files[0].url,"Continue Watching must launch the first file");
    if (action === "Resume opening") return;
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,120);
  } else {
    await openDetail(detail,route.providers,type,id);
    if (n) {
      const button = document.createElement("button");
      button.setAttribute("data-action","open-episode");
      button.setAttribute("data-video-id","tt7:1:1");
      await handleDetailClick(button);
    }
    await flush();
    if (action === "show filtered") {
      if (!detail.querySelector('[data-action="show-filtered"]')) {
        await handleDetailClick(detail.querySelector('[data-action="toggle-sources"]'));
        await flush();
      }
      const reveal = detail.querySelector('[data-action="show-filtered"]');
      assert.ok(reveal);
      await handleDetailClick(reveal);
      await flush();
    } else if (action === "row" || action === "opening") { await handleDetailClick(detail.querySelector('[data-action="toggle-sources"]')); await flush(); }
    if (action === "private opening") {
      const button = detail.querySelector('[data-action="private-playback"]');
      assert.ok(button);
      await handleDetailClick(button);
      await flush();
      assert.equal(button.getAttribute("aria-pressed"),"true");
    }
    await handleDetailClick(detail.querySelector(action === "row" || action === "opening" || action === "show filtered" ?
      '[data-action="play-stream"][data-base="a"][data-index="0"]' : '[data-action="play-best"]'));
    await flush();
    if (!action.endsWith("opening")) playing();
    if (n === 2) { await next(); playing(); }
  }
  assert.equal(video()?.src,files[0].url);
}
for (const n of [0,1,2]) for (const kind of ["direct mp4","proxy mp4"]) {
  for (const action of n === 2 ? ["Next"] : ["Watch","row","Resume"]) for (const code of [2,3]) {
    test("verified release copies (" + n + ", " + kind + ", " + action + ", " + code + ")", async t => {
      const files = [1,2,3].map(i => listedCopy(n,i,kind));
      await startCopies(t,n,files,action);
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(300,code,code === 2 ? "HTTP 503" : "");
      assert.equal(video()?.src,files[1].url,"prefer another admitted copy");
      await interrupt(0,3);
      assert.equal(video()?.src,files[2].url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,300);
    });
  }
}

for (const n of [0,1,2]) for (const kind of ["direct mp4","proxy mp4"]) {
  for (const outage of [1,4,8]) test("every copy has a short outage (" + n + ", " + kind + ", " + outage + "s)", async t => {
    const files = [1,2,3].map(i => listedCopy(n,i,kind));
    await startCopies(t,n,files);
    const before = route.opens.slice();
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(300,2,"HTTP 503");
    assert.equal(video()?.src,files[1].url);
    await interrupt(0,4,"HTTP 503");
    assert.equal(video()?.src,files[2].url);
    await interrupt(0,4,"MEDIA_ELEMENT_ERROR: Format error");
    const attempted = [...before,files[1].url,files[2].url];
    await waitForRepair(t,Math.min(outage * 1000,4999));
    assert.deepEqual(route.opens,attempted);
    await waitForRepair(t,5000 - Math.min(outage * 1000,4999));
    assert.deepEqual(route.opens,[...attempted,files[0].url]);
    if (outage > 5) {
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,10000);
      assert.deepEqual(route.opens,[...attempted,files[0].url,files[0].url]);
    }
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,300);
  });
}

for (const n of [0,1]) for (const reason of ["team","edition","title","year","stated year","episode","different audio",
    "other add-on","denied","expired","listing","withdrawn","access","sample","torrent","wrong address","lower label",
    "profile rules","retry disabled","before picture","pause","other owner","changed mount","decoder resolution","active audio"]) {
  test("release retry guards (" + n + ", " + reason + ")", async t => {
    const first = listedCopy(n,1), other = listedCopy(n,2);
    const change = (before,after) => {
      other.url = other.url.replace(before,after);
      other.behaviorHints.filename = other.behaviorHints.filename.replace(before,after);
    };
    if (reason === "title") change("Harbour","Foreign");
    if (reason === "year") change(n ? "Harbour" : "2026",n ? "Harbour.1999" : "1999");
    if (reason === "episode") change(n ? "S01E01" : "2026","S01E02");
    if (reason === "stated year") other.title = "Harbour (1999)\n"+other.behaviorHints.filename;
    if (reason === "sample") change("-Crew","-Crew-sample");
    if (reason === "edition") other.behaviorHints.bingeGroup = "different";
    if (reason === "team") change("-Crew","-Other");
    if (reason === "different audio") other.description = "Audio: French";
    if (reason === "torrent") { delete other.url; other.infoHash = "1".repeat(40); other.fileIdx = 1; }
    if (reason === "wrong address") other.url = other.url.replace("Harbour","Foreign");
    if (reason === "lower label") { other.name = "[RD+] 1080p"; change("2160p","1080p"); }
    if (reason === "expired") other.url += "?expires=10000";
    if (reason === "access") other.url = other.url.replace("https://","https://user@");
    const rows = reason === "other add-on" ? [first] : [first,other];
    const extra = reason === "other add-on" ? [{transportUrl:"b",addonName:"B",streams:[other]}] : [];
    await startCopies(t,n,rows,reason === "before picture" ? "opening" : "row",extra);
    if (reason === "listing") other.behaviorHints.videoSize++;
    if (reason === "withdrawn") rows.pop();
    if (reason === "other owner") closeDetail();
    if (reason === "changed mount") video().currentSrc = "https://wrong.invalid/file";
    if (reason === "profile rules") updateSettings({audioLang:"de"});
    if (reason === "retry disabled") {
      const { viewerLocal } = await import("./viewerLocal.ts");
      const { key } = viewerLocal("bad-source-auto-retry");
      localStorage.setItem(key,"false");
      t.after(() => localStorage.removeItem(key));
    }
    if (reason === "pause") video().pause();
    await interrupt(300,3,reason === "denied" ? "HTTP 403" : "");
    if (reason === "pause") {
      assert.deepEqual(route.opens,[first.url]);
      await video().play();
      await flush();
      assert.equal(video()?.src,other.url);
      return;
    }
    if (reason === "decoder resolution" || reason === "active audio") {
      assert.equal(video()?.src,other.url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      if (reason === "active audio") video().audioTracks = [{enabled:true,language:"fr"}];
      Object.assign(video(),reason === "decoder resolution" ? {videoWidth:1920,videoHeight:1080} : {videoWidth:3840,videoHeight:2160});
      video().dispatchEvent(new FakeEvent("playing"));
      assert.equal(player.isPlayerOpen(),false);
      return;
    }
    assert.deepEqual(route.opens,[first.url]);
  });
}

for (const [title,stem] of [["Spider-Man: Homecoming","Spider.Man.Homecoming"],["Blade Runner 2049","Blade.Runner.2049"],
    ["1917","1917"],["Catch-22","Catch.22"],["Oceans 8","Oceans.8"]]) {
  for (const mismatch of ["none","sequel","year","folder","wrong edition","wrong catalogue"]) {
    test("named film release (" + title + ", " + mismatch + ")", async t => {
      const files = [1,2].map(index => {
        const file = listedCopy(0,index);
        let name = stem + ".2026";
        if (index === 2 && mismatch === "sequel") name = stem+".2.2026";
        if (index === 2 && mismatch === "wrong edition") name += ".Extended";
        if (index === 2 && mismatch === "year" || mismatch === "wrong catalogue") name = stem+".1998";
        file.behaviorHints.filename = file.behaviorHints.filename.replace("Harbour.2026",name);
        file.url = "https://media.invalid/assets/" + (index === 2 && mismatch === "folder" ? "Foreign.1998/" : "") +
          "v" + index + "/files/" + file.behaviorHints.filename;
        file.title = title + " (2026)";
        return file;
      });
      await startCopies(t,0,files,"row",[],title);
      await interrupt(300,3);
      assert.deepEqual(route.opens,(mismatch === "none" ? files : files.slice(0,1)).map(file => file.url));
    });
  }
}
for (const n of [0,1,2]) for (const expires of [3,8]) {
  test("an expiring address cannot spend a delayed return (" + n + ", " + expires + ")", async t => {
    const original = recoveryFile(n,"direct mp4","old");
    original.url += "?expires=" + (Date.now() + expires*1000);
    const source = i => i === n ? original : recoveryFile(i,"direct mp4","old");
    await startRepair(t,n,"direct mp4",() => [original],false,source);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(300,2,"503");
    const before = route.opens.length;
    await interrupt(0,4,"");
    await waitForRepair(t,5000);
    if (expires > 5) {
      assert.equal(route.opens.length,before+1);
      await interrupt(0,4,"503");
      await waitForRepair(t,10000);
    }
    assert.equal(route.opens.length,before+(expires > 5 ? 1 : 0));
  });
}

for (const n of [0,1,2]) {
  for (const target of [0,120]) for (const clock of [0,300]) {
    test("an interrupted seek wins over a stale clock on a sibling (" + [n,target,clock] + ")", async t => {
      const files = [1,2].map(i => listedCopy(n,i));
      await startCopies(t,n,files);
      const old = video(), seek = host.querySelector("#pl-seek");
      old.currentTime = 300;
      old.dispatchEvent(new FakeEvent("timeupdate"));
      seek.getBoundingClientRect = () => ({left:0,width:old.duration});
      seek.setPointerCapture = () => {};
      seek.hasPointerCapture = () => true;
      for (const type of ["pointerdown","pointerup"]) {
        seek.dispatchEvent(new FakeEvent(type,{button:0,pointerId:1,clientX:target}));
      }
      assert.equal(old.currentTime,target);
      old.seeking = true;
      old.dispatchEvent(new FakeEvent("seeking"));
      await interrupt(clock,2,"HTTP 503");
      assert.equal(video()?.src,files[1].url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,target);
    });
  }
  test("a later file outage uses the latest witnessed copy and clock (" + n + ")", async t => {
    const files = [1,2,3].map(i => listedCopy(n,i));
    await startCopies(t,n,files);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(300,2,"HTTP 503");
    assert.equal(video()?.src,files[1].url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,300);
    await interrupt(675,2,"HTTP 503");
    assert.equal(video()?.src,files[2].url);
    await interrupt(0,4,"HTTP 503");
    await waitForRepair(t,5000);
    assert.equal(video()?.src,files[1].url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,675);
  });
  for (const action of ["seek","skip","Back","pause","auth","held","online","unsolicited seek"]) {
    test("interruption during the first file outage wait (" + n + ", " + action + ")", async t => {
      const original = recoveryFile(n,"direct mp4","old");
      await startRepair(t,n,"direct mp4",() => [original]);
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(300,2,"HTTP 503");
      const before = route.opens.length;
      const first = await interrupt(0,4,"");
      if (action === "seek") host.querySelector("#pl-rew").click();
      if (action === "skip") host.querySelector("#pl-ff").click();
      if (action === "seek" || action === "skip") {
        assert.equal(first.currentTime,0,"a failed reload has no usable playhead");
        // The failed media element never emits seeked in Chrome.
        first.seeking = true;
        first.dispatchEvent(new FakeEvent("seeking"));
      }
      if (action === "Back") player.close();
      if (action === "pause") first.dispatchEvent(new FakeEvent("pause"));
      if (action === "auth") first.error = {code:2,message:"HTTP 403"};
      if (action === "unsolicited seek") {
        first.seeking = true;
        first.dispatchEvent(new FakeEvent("seeking"));
      }
      if (action === "held") document.hidden = true;
      if (action === "online") {
        const original = Object.getOwnPropertyDescriptor(globalThis,"navigator");
        Object.defineProperty(globalThis,"navigator",{ value:{onLine:false},configurable:true });
        t.after(() => Object.defineProperty(globalThis,"navigator",original));
        window.dispatchEvent(new Event("offline"));
      }
      t.after(() => { document.hidden = false; window.dispatchEvent(new Event("online")); });
      await waitForRepair(t,5000);
      if (!["seek","skip"].includes(action)) {
        assert.equal(route.opens.length,before);
        if (action === "Back" || action === "auth" || action === "unsolicited seek") return;
        if (action === "pause") await first.play();
        if (action === "held") { document.hidden = false; document.dispatchEvent(new FakeEvent("visibilitychange")); }
        if (action === "online") { navigator.onLine = true; window.dispatchEvent(new Event("online")); }
        await flush();
      }
      assert.equal(route.opens.length,before+1);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,action === "seek" ? 290 : action === "skip" ? 310 : 300);
    });
  }
}

for (const n of [0,1]) for (const condition of ["expired","withdrawn","changed heading"]) {
  test("a waiting release copy loses admission (" + n + ", " + condition + ")", async t => {
    const files = [1,2,3].map(i => listedCopy(n,i));
    if (condition === "expired") files[2].url += "?expires=" + (Date.now()+3000);
    await startCopies(t,n,files);
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await interrupt(300,3);
    assert.equal(video()?.src,files[1].url);
    if (condition === "expired") await waitForRepair(t,4000);
    if (condition === "withdrawn") files.pop();
    if (condition === "changed heading") files[2].title = "Other (1999)";
    await interrupt(0,3);
    assert.deepEqual(route.opens,[files[0].url,files[1].url]);
  });
}

for (const n of [0,1]) for (const kind of ["direct mp4","proxy mp4"]) {
  for (const code of [2,3]) for (const rule of ["byte hint","over by one","at cap","reported GB","reported MB","unknown hidden","unknown allowed",
      "unknown audio","hidden term","required term","revealed row","changed cap","changed before third","unlimited"]) {
    test("automatic copy respects source checks (" + n + ", " + kind + ", " + code + ", " + rule + ")", async t => {
      const files = [1,2,3].map(i => listedCopy(n,i,kind));
      const [first,second,third] = files;
      const { sourcePreferenceEditor } = await import("./sourcePreferences.ts");
      const local = rule === "unknown hidden" ? "hideUnknownSize" : rule === "unknown audio" ? "hideUnknownAudio" : null;
      if (local) {
        const editor = sourcePreferenceEditor();
        assert.equal(editor.values[local],false);
        editor.toggle(local);
        assert.equal(sourcePreferenceEditor().values[local],true);
      }
      const settings = { maxFileSizeGB:rule === "unlimited" ? 0 : 5, hideWords:rule === "hidden term" ? ".v2." : "",
        requireWords:rule === "required term" ? ".v1.,.v3." : "" };
      const saved = getSettings();
      const restore = Object.fromEntries(Object.keys(settings).map(key=>[key,saved[key]]));
      t.after(() => {
        updateSettings(restore);
        if (local && sourcePreferenceEditor().values[local]) sourcePreferenceEditor().toggle(local);
      });
      if (["byte hint","unlimited"].includes(rule)) second.behaviorHints.videoSize = 7_000_000_000;
      if (rule === "at cap" || rule === "over by one") second.behaviorHints.videoSize = 5_000_000_000 + Number(rule === "over by one");
      if (rule === "reported GB") second.description = "Audio: English 7 GB";
      if (rule === "reported MB") second.description = "Audio: English 7168 MB";
      if (rule.startsWith("unknown")) {
        if (rule !== "unknown allowed") first.description = third.description = "Audio: English 3 GB";
        delete second.behaviorHints.videoSize;
      }
      if (rule === "revealed row") {
        settings.hideWords = ".v1.";
        second.behaviorHints.videoSize = 7_000_000_000;
      }
      updateSettings(settings);
      await startCopies(t,n,files,rule === "revealed row" ? "show filtered" : "row");
      assert.deepEqual(route.opens,[first.url]);
      if (rule === "changed cap") updateSettings({maxFileSizeGB:1});
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(300,code,code === 2 ? "HTTP 503" : "");
      if (rule === "changed before third") {
        assert.equal(video()?.src,second.url);
        updateSettings({maxFileSizeGB:1});
        await interrupt(0,3);
        assert.deepEqual(route.opens,[first.url,second.url]);
      } else if (["changed cap","revealed row"].includes(rule)) {
        assert.deepEqual(route.opens,[first.url]);
      } else {
        const expected = ["at cap","unlimited","unknown allowed"].includes(rule) ? second : third;
        assert.deepEqual(route.opens,[first.url,expected.url]);
        if (expected === third) {
          await interrupt(0,3);
          assert.deepEqual(route.opens,[first.url,third.url],"hidden files stay excluded after a later failure");
        }
      }
    });
  }
  for (const code of [2,3]) for (const mode of ["alias of picked","alias of copy","same exact","conflicting name","conflicting title","other installation",
      "different signature","same origin","alias hidden by settings"]) {
    test("automatic copy counts canonical addresses (" + n + ", " + kind + ", " + code + ", " + mode + ")", async t => {
      const [first,second,third] = [1,2,3].map(i => listedCopy(n,i,kind));
      const picked = mode === "alias of picked" || mode === "same origin";
      const target = picked ? first : second;
      const address = target.url;
      const signed = !n || kind === "direct mp4";
      if (signed) target.url += "?token=abc&sig=xyz";
      const alias = structuredClone(target);
      alias.url = signed ? address + "?sig=xyz&token=abc" : address.replace("media.invalid/","MEDIA.invalid:443/");
      if (mode === "same origin") alias.url = alias.url.replace("media.invalid/","MEDIA.invalid:443/");
      if (mode === "same exact") alias.url = target.url;
      if (mode === "different signature") alias.url = signed ? address + "?sig=qrs&token=def" : address.replace("e.auth.copy2","e.auth.another");
      if (mode === "conflicting name") alias.behaviorHints.filename = "Other.1999.2160p.WEB-DL.x264-Other.mp4";
      if (mode === "conflicting title" || mode === "other installation") alias.title = "Foreign (1999)";
      if (mode === "alias hidden by settings") {
        alias.title = "blocked";
        updateSettings({hideWords:"blocked"});
        t.after(()=>updateSettings({hideWords:""}));
      }
      const extras = mode === "other installation" ? [{transportUrl:"b",addonName:"B",streams:[alias]}] : [];
      const files = picked ? [first,alias,second,third] : extras.length ? [first,second,third] : [first,second,alias,third];
      await startCopies(t,n,files,"row",extras);
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(300,code,code === 2 ? "HTTP 503" : "");
      const conflict = ["conflicting name","conflicting title","other installation","alias hidden by settings"].includes(mode);
      assert.equal(video()?.src,conflict ? third.url : second.url);
      if (!conflict) {
        await interrupt(0,3);
        assert.equal(video()?.src,mode === "different signature" ? alias.url : third.url);
      }
    });
  }
}

for (const mode of ["Next", "automatic", "launch", "launch automatic", "prepared Next", "prepared automatic", "unseen", "no dimensions", "late dimensions", "closed", "withdrawn", "sibling", "interrupted seek"]) {
  test("revisit the saved episode only after seeing its picture in this player (" + mode + ")", async t => {
    const launch = mode.startsWith("launch");
    await start(t,row,{},undefined,false,playing,undefined,launch ? 2 : 1);
    if (!launch) await next();
    assert.equal(video().src,row(2,1).url);
    const second = video();
    if (mode.endsWith("dimensions")) {
      second.dispatchEvent(new FakeEvent("playing"));
      if (mode === "late dimensions") {
        Object.assign(second,{videoWidth:3840,videoHeight:2160});
        second.dispatchEvent(new FakeEvent("resize"));
      }
    } else if (!launch && mode !== "unseen") playing();
    route.saved = { "tt7:1:2":485.5, "tt7:1:3":617 };
    route.progress = [];
    t.after(() => { delete route.saved; delete route.progress; });
    assert.equal(player.handlePlayerGamepad({ action:"previous" }),true);
    await flush();
    assert.equal(video()?.src,row(1,1).url);
    let first = playing();
    // A delayed event from the retired player must never turn a mere opening into a visit.
    Object.assign(second,{videoWidth:3840,videoHeight:2160});
    second.dispatchEvent(new FakeEvent("playing"));
    second.dispatchEvent(new FakeEvent("resize"));
    if (mode === "closed") {
      player.close();
      await handleDetailClick(detail.querySelector('[data-action="play-best"]'));
      await flush();
      first = playing();
      assert.equal(first.src,row(1,1).url);
    }
    let prepared;
    if (mode.startsWith("prepared")) {
      const make = document.createElement.bind(document);
      t.mock.method(document,"createElement",(...args) => {
        const element = make(...args);
        if (args[0] === "video") prepared = element;
        return element;
      });
      t.mock.method(globalThis,"fetch",async () => new Response(new Uint8Array([1,2]),{ status:206,
        headers:{ "Content-Range":"bytes 0-1/1000000", "Content-Length":"2" } }));
      first.buffered = { length:1, start:() => 0, end:() => first.duration };
      first.currentTime = 1450;
      first.dispatchEvent(new FakeEvent("timeupdate"));
      await flush();
      assert.equal(prepared?.preload,"auto");
    }
    if (mode === "withdrawn") {
      const before = route.opens.length;
      const stale = host.querySelector("#pl-next");
      route.meta = { ...route.meta, id:"tt8", name:"Another show" };
      await openDetail(detail, [], "series", "tt8");
      stale.click();
      await flush();
      assert.equal(route.opens.length,before);
      return;
    }
    if (mode.endsWith("automatic")) {
      Object.assign(first,{currentTime:first.duration,ended:true});
      first.dispatchEvent(new FakeEvent("ended"));
      await flush();
    } else await next();
    if (mode === "sibling") await fail();
    const resumed = video();
    assert.equal(resumed?.src,row(2,mode === "sibling" ? 2 : 1).url);
    if (prepared) assert.ok(resumed === prepared);
    route.progress.length = 0;
    resumed.seekable = { length:1, start:() => 0, end:() => resumed.duration };
    resumed.dispatchEvent(new FakeEvent("loadedmetadata"));
    resumed.dispatchEvent(new FakeEvent("timeupdate"));
    assert.equal(resumed.currentTime,0);
    assert.deepEqual(route.progress,[]);
    if (mode === "interrupted seek") {
      resumed.currentTime = 191;
      resumed.dispatchEvent(new FakeEvent("seeking"));
      resumed.dispatchEvent(new FakeEvent("seeked"));
    }
    playing();
    assert.equal(resumed.currentTime, ["closed","unseen","no dimensions"].includes(mode) ? 0 : mode === "interrupted seek" ? 191 : 485.5);
    // This is a deliberate second move, outside the double-press window.
    const later = Date.now() + 1000;
    t.mock.method(Date,"now",() => later);
    await next();
    assert.equal(video()?.src,row(3,1).url);
    assert.equal(playing().currentTime,0,"a different, unwatched successor still starts from zero");
  });
}

for (const n of [0,1]) for (const kind of ["direct mp4","proxy mp4"]) {
  for (const keep of [true,false]) {
    test("copy admission respects the selected order (" + n + ", " + kind + ", " + keep + ")", async t => {
      const files = [1,2,3].map(i => listedCopy(n,i,kind));
      files[2].description = "Audio: English 3 GB";
      if (!keep) files[0].description = files[2].description;
      const useAddonOrder = getSettings().useAddonOrder;
      t.after(() => updateSettings({ useAddonOrder }));
      updateSettings({useAddonOrder:keep});
      await startCopies(t,n,files,"row");
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(300,3);
      assert.deepEqual(route.opens,[files[0].url,files[keep ? 1 : 2].url]);
    });
  }
  for (const [labels,allowed] of [
    ["3 GB 7210 MB",false], ["4200 MB 7210 MB",false], ["3 GB 6 GB",false], ["3 GB 6 GiB",false],
    ["3 GB 7 210 MiB",false], ["3 GB 5 GB",true], ["5100 MB",true], ["5120 MiB",true], ["5121 MB",false],
    ["3 GB 9999 MB/s",true], ["3 GB 7 GBps",true], ["3 GB 2026 400 MB",true], ["3 GB 3840 x 2160 800 MB",true],
  ]) {
    test("copy admission checks every size, not rates or years (" + n + ", " + kind + ", " + labels + ")", async t => {
      const files = [1,2,3].map(i => listedCopy(n,i,kind));
      files[1].description = "Audio: English " + labels;
      const {useAddonOrder,maxFileSizeGB} = getSettings();
      t.after(() => updateSettings({useAddonOrder,maxFileSizeGB}));
      updateSettings({useAddonOrder:true,maxFileSizeGB:5});
      await startCopies(t,n,files,"row");
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(300,3);
      assert.deepEqual(route.opens,[files[0].url,files[allowed ? 1 : 2].url]);
    });
  }
  for (const mode of ["fresh conflict","changed bytes","new conflict","irrelevant change","equivalent","stale picked"]) {
    test("copy admission checks aliases again at issue (" + n + ", " + kind + ", " + mode + ")", async t => {
      const files = [1,2,3,4].map(i => listedCopy(n,i,kind));
      const target = files[mode === "stale picked" ? 0 : 2];
      const alias = structuredClone(target);
      if (!n || kind === "direct mp4") {
        target.url += "?token=t&sig=s";
        alias.url += "?sig=s&token=t";
      }
      alias.url = alias.url.replace("media.invalid/","MEDIA.invalid:443/");
      const other = structuredClone(files[3]);
      other.url = "https://other.invalid/extra.mp4";
      const streams = mode === "new conflict" ? [other] : [alias,other];
      await startCopies(t,n,files,"row",[{transportUrl:"b",addonName:"B",streams}]);
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(300,3);
      assert.deepEqual(route.opens,[files[0].url,files[1].url]);
      if (mode === "changed bytes") alias.behaviorHints.videoSize = 9_000_000_000;
      else if (mode === "irrelevant change") other.title = "Elsewhere (2000)";
      else if (mode !== "equivalent") alias.title = "Foreign (1999)";
      if (mode === "new conflict") streams.push(alias);
      await interrupt(0,3);
      const conflict = !["irrelevant change","equivalent"].includes(mode);
      const expected = mode === "stale picked" ? files.slice(0,2) : [files[0],files[1],files[conflict ? 3 : 2]];
      assert.deepEqual(route.opens,expected.map(row => row.url));
    });
  }
}

for (const n of [0,1]) for (const kind of ["direct mp4","proxy mp4"]) {
  for (const mode of ["during fallback","during return","unchanged","unrelated","Back","pause","withdrawn"]) {
    test("copy return rechecks the original before a delayed reconnect (" + n + ", " + kind + ", " + mode + ")", async t => {
      const files = [1,2,3].map(i => listedCopy(n,i,kind));
      const alias = structuredClone(files[0]);
      if (!n || kind === "direct mp4") {
        files[0].url += "?token=t&sig=s";
        alias.url += "?sig=s&token=t";
      }
      alias.url = alias.url.replace("media.invalid/","MEDIA.invalid:443/");
      const extra = {url:"https://other.invalid/extra.mp4"};
      await startCopies(t,n,files,"row",[{transportUrl:"b",addonName:"B",streams:[alias,extra]}]);
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(300,2,"HTTP 503");
      assert.equal(video()?.src,files[1].url);
      if (mode === "during fallback") alias.title = "Foreign (1999)";
      await interrupt(0,3);
      if (mode !== "during fallback") {
        assert.equal(video()?.src,files[2].url);
        await interrupt(0,3);
      }
      const opened = files.slice(0,mode === "during fallback" ? 2 : 3).map(row => row.url);
      await waitForRepair(t,4999);
      assert.deepEqual(route.opens,opened);
      if (mode === "during return") alias.title = "Foreign (1999)";
      if (mode === "unrelated") extra.title = "Foreign (1999)";
      if (mode === "Back") player.close();
      if (mode === "pause") video().dispatchEvent(new FakeEvent("pause"));
      if (mode === "withdrawn") {
        const { viewerLocal } = await import("./viewerLocal.ts");
        const { key } = viewerLocal("bad-source-auto-retry");
        localStorage.setItem(key,"false");
        t.after(() => localStorage.removeItem(key));
      }
      await waitForRepair(t,2001);
      if (mode === "unchanged" || mode === "unrelated") {
        assert.deepEqual(route.opens,[...opened,files[0].url]);
        video().dispatchEvent(new FakeEvent("loadedmetadata"));
        assert.equal(playing().currentTime,300);
      } else assert.deepEqual(route.opens,opened);
    });
  }
}

for (const n of [0,1]) for (const kind of ["direct mp4","proxy mp4"]) {
  for (const [title,stem] of [["L'été d'Amy","Lete.dAmy"],["Bill & Ted","Bill.and.Ted"],["Space: 1999","Space.1999"]]) {
    for (const action of ["row","Watch","Resume"]) test("release display (" + [n,kind,title,action] + ")", async t => {
      const files = [1,2].map(i => {
        const file = listedCopy(n,i,kind);
        const label = n ? stem + ".2026" : stem;
        file.behaviorHints.filename = file.behaviorHints.filename.replace("Harbour",label);
        file.url = file.url.replace("Harbour",label);
        file.title = "2160p WEB-DL x264\n" + file.behaviorHints.filename;
        file.description = "📦 1.4 GB\nSource: WEB-DL\nAudio: English";
        return file;
      });
      await startCopies(t,n,files,action,[],title);
      await interrupt(300,3);
      assert.equal(video()?.src,files[1].url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,300);
    });
  }
  for (const heading of ["Foreign (1999)","Harbour UK (2026)","Harbour (1999)","S02E04","Trailer","Foreign.2026.2160p-Crew.mp4",
      "[TB+]","P2P","Audio: commentary only","rank","host","replacement host","name","year"]) {
    test("release evidence (" + [n,kind,heading] + ")", async t => {
      const [first,other,last] = [1,2,3].map(i => listedCopy(n,i,kind));
      if (heading === "host") other.url = other.url.replace("media.invalid","other.invalid");
      else if (heading === "replacement host") other.url = other.url.replace("https://","http://");
      else if (heading === "year") for (const row of [first,other]) {
        const initial = n ? "Harbour" : "Harbour.2026";
        row.url = row.url.replace(initial,"Harbour.1998");
        row.behaviorHints.filename = row.behaviorHints.filename.replace(initial,"Harbour.1998");
      }
      else other.title = (heading === "rank" ? "Foreign (1999)" : heading) + "\n" + other.behaviorHints.filename;
      const files = heading === "rank" ? [first,other,last] : [first,other];
      await startCopies(t,n,files,"row",[],heading === "name" ? "Different" : "Harbour");
      await interrupt(300,3);
      if (heading === "rank") assert.equal(video()?.src,last.url);
      else if (heading === "Foreign (1999)") assert.equal(video()?.src,other.url);
      else assert.deepEqual(route.opens,[first.url]);
    });
  }
  for (const variant of ["only","unknown first","mixed first","strict","commentary"]) {
    test("release last audio (" + [n,kind,variant] + ")", async t => {
      const [first,other,last] = [1,2,3].map(i => listedCopy(n,i,kind));
      first.description = "Audio: English";
      other.description = "Audio: French";
      if (variant === "mixed first") last.description = "Audio: MULTi";
      const files = variant.endsWith("first") ? [first,other,last] : [first,other];
      const { useAddonOrder } = getSettings();
      t.after(() => updateSettings({ useAddonOrder }));
      await startCopies(t,n,files,"row",[],"Harbour",{preferredAudioOnly:variant === "strict",useAddonOrder:true});
      await interrupt(300,3);
      if (variant === "strict") return assert.deepEqual(route.opens,[first.url]);
      if (files.length === 3) {
        assert.equal(video()?.src,last.url);
        await interrupt(0,3);
      }
      assert.equal(video()?.src,other.url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      video().audioTracks = [{enabled:true,language:"fr",kind:variant === "commentary" ? "commentary" : "main"}];
      assert.equal(playing().currentTime,300);
      assert.equal(player.isPlayerOpen(),variant !== "commentary");
    });
  }
}

for (const n of [0,1]) for (const kind of ["direct mp4","proxy mp4"]) {
  for (const reason of ["410","404","empty","decode","network","silent","buffered","pause","hidden","live clock",
      "lower","conflict","forbidden","explicit language","different language","no group","no group conflict","no credit","no credit conflict",
      "own upload","different provider","teaser","interview","sequel","tiny clip","wrong service","no proof","printed name","wrong route",
      "withdrawn","changed owner","restricted","bad filename","no code","resume","private","hash","expired","uncached","title","raw torrent","header","frozen frame","row","distinct version"]) {
    test("first picture recovery (" + [n,kind,reason] + ")", async t => {
      const a = listedCopy(n,1,kind);
      a.description = "📁 2.79 GB\n" + a.behaviorHints.filename;
      if (reason.startsWith("no group")) delete a.behaviorHints.bingeGroup;
      if (reason.startsWith("no credit")) {
        a.behaviorHints.filename = a.behaviorHints.filename.replace("-Crew","");
        a.description = a.description.replace("-Crew","");
        a.url = a.url.replace("-Crew","");
      }
      const b = structuredClone(a);
      b.url = b.url.replace("copy1","copy2");
      if (reason === "no group conflict" || reason === "no credit conflict") {
        b.behaviorHints.filename = b.behaviorHints.filename.replace("V1","V2");
        b.description = b.description.replace("V1","V2");
        b.url = b.url.replace("V1","V2");
      }
      if (reason === "own upload" || reason === "different provider") {
        a.behaviorHints.bingeGroup = "provider|" + "a".repeat(40);
        b.behaviorHints.bingeGroup = (reason === "own upload" ? "provider|" : "other|") + "b".repeat(40);
      }
      if (reason === "teaser") b.title = "Teaser";
      if (reason === "interview") b.title = "Behind the Scenes";
      if (reason === "sequel") b.title = "Harbour II (2028)";
      if (reason === "tiny clip") b.behaviorHints.videoSize = 42_000_000;
      if (reason === "hash") {
        a.behaviorHints.videoHash = "1".repeat(16);
        b.behaviorHints.videoHash = "2".repeat(16);
      }
      if (reason === "expired") b.url += "?expires=10000";
      if (reason === "uncached") b.description += "\n[RD Download]";
      if (reason === "raw torrent") { delete b.url; b.infoHash = "1".repeat(40); b.fileIdx = 0; }
      if (reason === "header") b.behaviorHints.proxyHeaders = {request:{Origin:"https://other.invalid"}};
      if (reason === "title") b.description += "\nHarbour UK (2026)";
      if (reason === "distinct version") {
        b.behaviorHints.filename = b.behaviorHints.filename.replace("V1","V2");
        b.url = b.url.replace("V1","V2");
        b.description = b.description.replace("V1","V2");
      }
      if (reason === "wrong service") b.name = "[TB+] 4K";
      if (reason === "no proof" || reason === "printed name") delete b.behaviorHints.filename;
      if (reason === "no proof") delete b.description;
      if (reason === "bad filename") b.behaviorHints.filename = b.behaviorHints.filename.replace("-Crew","-Other");
      if (reason === "wrong route") b.url = b.url.replace("media.invalid","other.invalid");
      if (reason === "restricted") b.description += "\nAudio: English";
      if (reason.endsWith("language")) {
        a.description += "\nAudio: English";
        b.description += "\nAudio: French";
      }
      const files = [a,b];
      if (reason === "conflict") files.push({...b,behaviorHints:{...b.behaviorHints,filename:"Other.mp4"}});
      const watches = new Set();
      let now = Date.now();
      t.mock.method(Date,"now",() => now);
      t.mock.method(window,"setInterval",(watch,ms) => {
        if (ms === 1000) watches.add(watch);
        return watch;
      });
      t.mock.method(window,"clearInterval",watch => watches.delete(watch));
      const action = reason === "resume" ? "Resume opening" : reason === "row" ? "opening" :
        reason === "private" ? "private opening" : "Watch opening";
      await startCopies(t,n,files,action,[],"Harbour",
        {preferredAudioOnly:reason === "explicit language"});
      const original = video();
      if (reason === "withdrawn") files.splice(1);
      if (reason === "changed owner") closeDetail();
      if (reason === "restricted") updateSettings({audioLang:"de", preferredAudioOnly:true});
      if (["silent","buffered","pause","hidden","live clock","frozen frame"].includes(reason)) {
        if (reason === "frozen frame") playing();
        original.readyState = reason === "buffered" || reason === "live clock" ? 4 : 0;
        if (reason === "pause") original.pause();
        if (reason === "hidden") document.hidden = true;
        t.after(()=>{ document.hidden = false; });
        for (let i = 0; i < 47; i++) {
          if (reason === "live clock") original.currentTime += 1;
          now += 1000;
          for (const poll of [...watches]) poll();
          await flush();
          if (i < 44) assert.deepEqual(route.opens,[a.url]);
        }
      } else await interrupt(0,reason === "network" ? 2 : reason === "decode" ? 3 : reason === "no code" ? 1 : 4,
        reason === "forbidden" ? "HTTP 403" : reason === "404" ? "HTTP 404" : reason === "empty" ? "" : "HTTP 410");
      // A proxy must supply its own file evidence even when a row prints a name.
      if ((reason === "printed name" && kind === "proxy mp4") ||
          !["410","404","empty","decode","network","silent","buffered","lower","different language","no group","no credit",
          "own upload","resume","frozen frame","row","distinct version","printed name"].includes(reason)) {
        assert.deepEqual(route.opens,[a.url]);
        return;
      }
      assert.deepEqual(route.opens,[a.url,b.url]);
      const active = video();
      active.dispatchEvent(new FakeEvent("loadedmetadata"));
      if (reason === "lower") {
        Object.assign(active,{videoWidth:1280,videoHeight:720});
        active.dispatchEvent(new FakeEvent("playing"));
        assert.equal(player.isPlayerOpen(),false);
      } else {
        if (reason === "different language") active.audioTracks = [{enabled:true,kind:"main",language:"fr"}];
        assert.equal(playing().currentTime,reason === "resume" ? 120 : 0);
        assert.equal(video(),active);
      }
    });
  }
}

for (const n of [0,1]) for (const kind of ["proxy mp4","playback mp4","direct mp4"]) {
  for (const shape of ["duplicate","no size","changed name","stale","denied","conflicting original","conflicting new",
      "incomplete","other host","expired","mixed route","new episode","new group","unrelated","filtered","empty"]) {
    test("an ambiguous refresh keeps only the witnessed address (" + [n,kind,shape] + ")", async t => {
      const original = recoveryFile(n,kind,"original");
      const next = recoveryFile(n,kind,"replacement");
      if (shape !== "duplicate") {
        delete original.behaviorHints.videoSize;
        delete next.behaviorHints.videoSize;
      }
      if (shape === "new group") next.behaviorHints.bingeGroup = "unrelated";
      if (shape === "expired") next.url += "?expires=200";
      if (shape === "changed name") next.behaviorHints.filename = next.behaviorHints.filename.replace("Crew","Other");
      if (shape === "new episode") next.url = next.url.replace(n ? "S01E01" : "2026",n ? "S01E02" : "1999");
      if (shape === "other host") next.url = next.url.replace("media.invalid","other.invalid");
      if (shape === "mixed route") next.url = recoveryFile(n,kind === "proxy mp4" ? "direct mp4" : "proxy mp4","replacement").url;
      if (shape === "filtered") next.description = "Audio: French";
      const fresh = shape === "empty" ? [] : [next];
      if (shape === "unrelated") fresh[0] = listedCopy(n,3,kind);
      if (shape === "conflicting new") fresh.push({...next,name:"[TB+] 4K"});
      if (shape === "conflicting original") fresh.push({...original,name:"[TB+] 4K"});
      await startCopies(t,n,shape === "duplicate" ? [original,structuredClone(original)] : [original]);
      route.read = () => [{transportUrl:"a",addonName:"A",streams:fresh,incompleteIdentity:shape === "incomplete"}];
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(320,2,shape === "denied" ? "HTTP 403" : "HTTP 503");
      await waitForRepair(t,4999);
      assert.deepEqual(route.opens,[original.url],"no new URL or speculative restart");
      if (shape === "stale") updateSettings({audioLang:"de"});
      await waitForRepair(t,1);
      if (shape !== "no size" && shape !== "duplicate") return assert.deepEqual(route.opens,[original.url]);
      assert.deepEqual(route.opens,[original.url,original.url]);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,320);
    });
  }
}

for (const n of [0,1,2]) for (const action of ["plays","network again","empty text","Back","seek twice","controller","stale","switch","pause","auth","expired"]) {
  if (n === 0 && action === "switch") continue;
  test("one fast read before the two bounded waits (" + [n,action] + ")", async t => {
    const original = recoveryFile(n,"direct mp4","old");
    const reads = await startRepair(t,n,"direct mp4",() => [original]);
    const before = route.opens.slice();
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const old = await interrupt(340,2,"HTTP 503");
    assert.deepEqual(route.opens,[...before,original.url]);
    assert.notEqual(video(),old);
    if (action === "plays") {
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,340);
      await waitForRepair(t,15000);
      assert.equal(route.opens.length,before.length+1);
      return;
    }
    Object.assign(video(),{duration:NaN,readyState:0});
    const quick = await interrupt(0,action === "network again" ? 2 : 4,action === "auth" ? "403 Forbidden" : "");
    if (action === "Back") player.close();
    if (action === "switch") { await waitForRepair(t,501); await next(); await flush(); }
    if (action === "stale") updateSettings({audioLang:"de"});
    if (action === "pause") quick.dispatchEvent(new FakeEvent("pause"));
    if (action === "expired") quick.error = {code:4,message:"HTTP 410 Link expired"};
    if (action === "seek twice") for (const _ of [1,2]) host.querySelector("#pl-ff").click();
    if (action === "controller") assert.equal(player.handlePlayerGamepad({action:"seekBack",multiplier:1}),true);
    await waitForRepair(t,4999);
    const requests = () => route.opens.filter(url => url === original.url).length;
    assert.equal(requests(),2);
    await waitForRepair(t,1);
    if (["Back","switch","stale","pause","auth","expired"].includes(action)) {
      await waitForRepair(t,20000);
      assert.equal(requests(),2);
      return;
    }
    assert.equal(requests(),3);
    const delayed = await interrupt(0,4,"");
    delayed.dispatchEvent(new FakeEvent("error"));
    await waitForRepair(t,9999);
    assert.equal(requests(),3);
    await waitForRepair(t,1);
    assert.equal(requests(),4);
    if (action === "seek twice" || action === "controller") {
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,action === "controller" ? 330 : 360);
    } else {
      await interrupt(0,2,"503");
      await waitForRepair(t,120000);
      assert.equal(requests(),4,"an intermediate error cannot refill the budget");
    }
    assert.deepEqual(reads,[n]);
  });
}

for (const n of [0,1]) for (const kind of ["direct mp4","proxy mp4"]) for (const strict of [false,true]) {
  test("a dead first URL keeps the preferred duplicate ahead of a foreign copy (" + [n,kind,strict] + ")", async t => {
    const first = listedCopy(n,1,kind);
    const files = ["English","French","English"].map((audio,i) => ({
      ...structuredClone(first), url:first.url.replace("copy1","copy"+(i+1)), description:"Audio: "+audio,
    }));
    const {useAddonOrder} = getSettings();
    t.after(() => updateSettings({useAddonOrder}));
    await startCopies(t,n,files,"Watch opening",[],"Harbour",{preferredAudioOnly:strict,useAddonOrder:true});
    await interrupt(0,4,"HTTP 410");
    assert.deepEqual(route.opens,[files[0].url,files[2].url]);
    await interrupt(0,4,"HTTP 410");
    assert.deepEqual(route.opens,strict ? [files[0].url,files[2].url] : [files[0].url,files[2].url,files[1].url]);
  });
}

for (const kind of ["proxy mp4","direct mp4"]) for (const mode of ["decode","network","two","second episode","wrong episode",
    "access denied","expired","no motion","mini","stale","protected","recovered","again","hidden","show hidden","hidden tick","mini tick","seek","failed opening"]) {
  test("final seconds retain only a verified next release after exhausted repairs (" + [kind,mode] + ")", async t => {
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const watches = new Set();
    t.mock.method(window,"setInterval",(fn,ms) => {
      if (ms === 1000) watches.add(fn);
      return fn;
    });
    t.mock.method(window,"clearInterval",fn => watches.delete(fn));
    async function tick(seconds) {
      for (let i = 0; i < seconds; i++) {
        t.mock.timers.tick(1000);
        for (const fn of [...watches]) fn();
        await flush();
      }
    }
    const openings = [];
    t.mock.method(globalThis,"fetch",async url => {
      openings.push(url);
      return mode === "failed opening" ? new Response(null,{status:503}) :
        new Response(new Uint8Array([1,2]),{status:206,headers:{"Content-Range":"bytes 0-1/1000000","Content-Length":"2"}});
    });
    const provider = "https://addon.invalid/manifest.json";
    route.providers = [{transportUrl:provider,manifest:{id:"a",name:"A",resources:["stream"]}}];
    t.after(() => {
      delete route.providers;
      delete route.progress;
      document.hidden = false;
      host.classList.remove("pl-mini");
    });
    const n = mode === "second episode" ? 2 : 1;
    const copies = mode === "two" ? [1,2] : [1];
    const file = (n,i) => listedCopy(n,i,kind);
    const target = file(mode === "wrong episode" ? n+2 : n+1,1);
    if (mode === "expired") target.url += "?expires="+(Date.now()+12000);
    const reads = [];
    const serve = id => {
      reads.push(id);
      const episode = +id.at(-1);
      return [{transportUrl:provider,addonName:"A",
        streams:episode===n+1 ? [target] : copies.map(i => file(episode,i))}];
    };
    await start(t,file,{},undefined,false,playing,serve);
    if (n === 2) { await next(); playing(); }
    const first = video();
    if (mode === "protected") first.textTracks = [{kind:"chapters",mode:"hidden",
      cues:[{text:"Post-credits scene",startTime:1498,endTime:1499}]}];
    first.buffered = {length:1,start:() => 0,end:() => 1500};
    route.progress = [];
    for (const at of mode === "no motion" ? [1489] : [1489,1490,1491,1492]) {
      first.currentTime = at;
      first.dispatchEvent(new FakeEvent("timeupdate"));
      await tick(1);
    }
    if (mode === "mini") host.classList.add("pl-mini");
    await interrupt(1493,mode === "decode" ? 3 : 2,mode === "access denied" ? "HTTP 403" : "HTTP 503");
    if (mode === "recovered" || mode === "again") {
      assert.notEqual(video(),first);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,1493);
      if (mode === "again") await interrupt(1494,3);
      await tick(30);
      assert.equal(route.opens.at(-1),file(n,1).url);
      assert.equal(host.querySelector("#up-next-stay")?.textContent === "Retry this episode",mode === "again");
      return;
    }
    // Each new media element receives its own definitive failure.
    let failed = first;
    for (let i = 0; i < 20; i++) {
      if (video() && video() !== failed) {
        failed = await interrupt(0,4,"HTTP 503");
        if (mode === "seek") host.querySelector("#pl-rew").click();
      }
      if (!host.querySelector("#up-next")?.hidden && host.querySelector("#up-next-stay")?.textContent === "Retry this episode") break;
      await tick(1);
    }
    const ok = ["decode","network","two","second episode","stale","hidden","show hidden","hidden tick","mini tick"].includes(mode) ||
      (kind === "proxy mp4" && mode === "failed opening");
    if (ok) {
      assert.equal(host.querySelector("#up-next-time")?.textContent,"10s",JSON.stringify(route.opens));
      assert.equal(host.querySelector("#up-next-time")?.hidden,false);
      if (mode === "two") assert.ok(route.opens.includes(file(n,2).url));
    }
    const count = reads.length;
    if (mode === "stale") target.behaviorHints.videoSize++;
    if (mode === "hidden tick") document.hidden = true;
    if (mode === "mini tick") host.classList.add("pl-mini");
    if (mode === "hidden" || mode === "show hidden") {
      document.hidden = true;
      document.dispatchEvent(new FakeEvent("visibilitychange"));
      if (mode === "show hidden") document.hidden = false;
    }
    await tick(11);
    assert.equal(route.opens.includes(target.url),ok && !["stale","hidden","show hidden","hidden tick","mini tick"].includes(mode));
    assert.equal(reads.length,count,"countdown must use the existing answer");
    assert.deepEqual(route.progress,[]);
    if (kind === "proxy mp4") assert.deepEqual(openings,[]);
  });
}

for (const control of ["button","keyboard","controller"]) for (const delay of [150,400,1600]) {
  test("a repeated Next on a fresh episode is a single press (" + [control,delay] + ")", async t => {
    let now = Date.now();
    t.mock.method(Date,"now",() => now);
    await start(t);
    async function press() {
      if (control === "controller") player.handlePlayerGamepad({action:"next"});
      else if (control === "keyboard") host.dispatchEvent(new FakeEvent("keydown",{key:"n",code:"KeyN",bubbles:true}));
      else host.querySelector("#pl-next").click();
      await flush();
    }
    await press();
    assert.equal(video().src,row(2,1).url);
    const second = playing();
    now += delay;
    second.currentTime = delay / 1000;
    second.dispatchEvent(new FakeEvent("timeupdate"));
    await press();
    assert.equal(video()?.src,row(delay === 1600 ? 3 : 2,1).url);
    if (delay < 1600) {
      now += 1000;
      second.currentTime += 1;
      second.dispatchEvent(new FakeEvent("timeupdate"));
      await press();
      assert.equal(video()?.src,row(3,1).url);
    }
  });
}

for (const first of ["Next","drawer","Previous","repair"]) for (const last of ["Next","keyboard","Previous","drawer","Back","retired detail"]) {
  test("the most recent episode choice owns a slow listing (" + [first,last] + ")", async t => {
    if (first === "repair") await openingRepair(t,"fresh",true);
    else await start(t,row,{},undefined,false,playing,undefined,2);
    let now = Date.now() + 1000;
    t.mock.method(Date,"now",() => now);
    const serve = route.read, pending = [], opened = route.opens.length;
    route.read = (id,opts) => new Promise(resolve => pending.push({episode:+id.at(-1),finish:() => resolve(serve(id,opts))}));
    const pick = async (action,n) => {
      if (action === "Next") await next();
      else if (action === "keyboard") host.dispatchEvent(new FakeEvent("keydown",{key:"n",code:"KeyN",bubbles:true}));
      else if (action === "Previous") player.handlePlayerGamepad({action:"previous"});
      else {
        host.querySelector("#pl-browse").click();
        const card = host.querySelectorAll(".pb-episode")[n - 1];
        assert.ok(card,"the original playing episode still owns the list while the target loads");
        card.onclick();
        if (card.isConnected) card.onclick();
      }
      await flush();
    };
    const a = first === "Previous" ? 1 : 3;
    await pick(first === "repair" ? "Next" : first,a);
    assert.deepEqual(pending.map(p => p.episode),[a]);
    now += 1600;
    if (last === "Back" || last === "retired detail") {
      if (last === "Back") player.close();
      else closeDetail();
      player.handlePlayerGamepad({action:"previous"});
      pending[0].finish();
      await flush();
      assert.equal(route.opens.length,opened);
      assert.equal(pending.length,1);
      return;
    }
    const b = last === "Next" || last === "keyboard" ? 3 : last === "Previous" || a === 3 ? 1 : 3;
    await pick(last,b);
    assert.deepEqual(pending.map(p => p.episode),a === b ? [a] : [a,b],"coalesce a repeat, honour a different target");
    if (pending.length > 1 && first === "Previous") {
      pending[0].finish();
      await flush();
      assert.equal(route.opens.length,opened);
    }
    pending.at(-1).finish();
    await flush();
    pending[0].finish();
    await flush();
    assert.equal(route.opens.length,opened+1);
    assert.equal(video()?.src,first === "repair" ? recoveryFile(b,"proxy mkv","old").url : row(b,1).url);
  });
}

test("a deliberate return through Previous allows Next to the episode just left", async t => {
  await start(t);
  await next();
  playing();
  assert.equal(player.handlePlayerGamepad({action:"previous"}),true);
  await flush();
  assert.equal(playing().src,row(1,1).url);
  await next();
  assert.equal(video()?.src,row(2,1).url);
});

function connectionForNext(t) {
  const descriptor = Object.getOwnPropertyDescriptor(globalThis,"navigator");
  const connection = Object.assign(new EventTarget(), {type:"wifi"});
  Object.defineProperty(globalThis, "navigator", { configurable: true, value:{onLine:true,connection} });
  t.after(() => {
    if (descriptor) Object.defineProperty(globalThis, "navigator", descriptor);
    else delete globalThis.navigator;
  });
  return async (online, byType = false) => {
    navigator.onLine = byType || online;
    connection.type = online ? "wifi" : (byType ? "none" : "wifi");
    if (!byType) window.dispatchEvent(new Event(online ? "online" : "offline"));
    connection.dispatchEvent(new Event("change"));
    await flush();
  };
}

function reachEnd(video) {
  Object.assign(video, { currentTime:video.duration, ended:true });
  video.dispatchEvent(new FakeEvent("ended"));
}

for (const action of ["Next","drawer","EOF","late EOF","new drawer","replacement","connection","after lookup",
    "Back","pause","seek","changed item","changed settings","changed order","changed drawer","changed from","new viewer"]) {
  test("an offline episode handoff stays local until the connection returns (" + action + ")", async t => {
    const online = connectionForNext(t);
    const first = await start(t);
    const calls = [];
    let release;
    route.read = id => {
      const n = +id.at(-1);
      calls.push(n);
      if (action === "after lookup" && calls.length === 1) return new Promise(resolve => { release = resolve; });
      return [{ transportUrl:"a", addonName:"A", streams:[row(n,1)] }];
    };
    const type = action === "connection";
    const panel = ["drawer","changed drawer"].includes(action);
    if (action !== "after lookup") await online(false,type);
    if (action === "EOF") reachEnd(first);
    else if (panel) drawer(3);
    else await next();
    if (action === "after lookup") {
      assert.ok(release);
      await online(false);
      release([{ transportUrl:"a", addonName:"A", streams:[row(2,1)] }]);
    }
    await flush();
    assert.equal(video(),first);
    assert.deepEqual(route.opens,[row(1,1).url]);
    if (action !== "after lookup") assert.deepEqual(calls,[]);
    if (action === "late EOF" || action === "new drawer") {
      if (action === "new drawer") { drawer(3); await flush(); }
      reachEnd(first);
    }
    if (action === "replacement") { drawer(3); await flush(); await next(); }
    if (action === "Back") player.close();
    if (action === "pause") first.dispatchEvent(new FakeEvent("pause"));
    if (action === "seek") {
      first.currentTime = 15;
      first.dispatchEvent(new FakeEvent("seeking"));
      first.dispatchEvent(new FakeEvent("seeked"));
    }
    if (action === "changed item") route.session.browse.item.videos[1].id = "unknown";
    if (action === "changed drawer") route.session.browse.item.videos[2].season++;
    if (action === "changed from") route.session.browse.item.videos[0].episode++;
    if (action === "changed order") route.session.browse.item.videos.splice(1,1);
    if (action === "changed settings") {
      const old = getSettings().preferredQuality;
      updateSettings({preferredQuality:old === 720 ? 1080 : 720});
      t.after(() => updateSettings({preferredQuality:old}));
    }
    if (action === "new viewer") closeDetail();
    await online(true,type);
    await online(true);
    await flush();
    const retired = ["Back","new viewer","pause","seek"].includes(action) || action.startsWith("changed ");
    const target = panel || action === "new drawer" ? 3 : 2;
    assert.deepEqual(route.opens,retired ? [row(1,1).url] : [row(1,1).url,row(target,1).url]);
    if (action !== "after lookup") assert.deepEqual(calls,retired ? [] : [target]);
    if (action === "pause" || action === "seek") {
      reachEnd(first);
      await flush();
      assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
    }
  });
}

test("a replay can advance after manual Next got an empty list across EOF", async t => {
  const first = await start(t);
  let release;
  const empty = [{transportUrl:"a", addonName:"A", streams:[]}];
  let reads = 0;
  route.read = () => ++reads === 1 ? new Promise(resolve => { release = resolve; }) : empty;
  await next();
  await flush();
  reachEnd(first);
  release(empty);
  await flush();
  assert.equal(video(), first);
  const previous = reads;
  route.read = () => {
    reads++;
    return [{transportUrl:"a", addonName:"A", streams:[row(2,1)]}];
  };
  reachEnd(first);
  await flush();
  assert.equal(reads, previous);
  Object.assign(first, {ended:false, currentTime:0});
  first.dispatchEvent(new FakeEvent("seeking"));
  first.dispatchEvent(new FakeEvent("seeked"));
  await flush();
  assert.equal(reads, previous);
  reachEnd(first);
  await flush();
  assert.deepEqual(route.opens, [row(1,1).url, row(2,1).url]);
});

for (const action of ["Next", "drawer", "EOF", "foreign EOF", "ending during Next", "ending after Next"]) {
  test("no allowed row keeps only a still playing episode (" + action + ")", async t => {
    const first = await start(t, row, { preferredAudioOnly: action !== "foreign EOF" });
    const foreign = row(2,1);
    foreign.behaviorHints.filename = foreign.behaviorHints.filename.replace("Crew", "Other");
    foreign.url = foreign.url.replace("Crew", "Other");
    foreign.description = "Audio: Italian";
    const rows = [{ transportUrl:"a", addonName:"A", streams:action === "foreign EOF" ? [foreign] :
      [{ name:"2160p", infoHash:"a".repeat(40), fileIdx:1 }] }];
    let release;
    route.read = () => action === "ending during Next" && !release ?
      new Promise(resolve => { release = resolve; }) : rows;
    if (action.endsWith("EOF")) reachEnd(first);
    else if (action === "drawer") drawer(3);
    else await next();
    await flush();
    if (action === "ending during Next" || action === "ending after Next") {
      assert.equal(video(), first);
      reachEnd(first);
      if (action === "ending during Next") release(rows);
      await flush();
    }
    if (first.ended) {
      assert.ok(!video());
      assert.deepEqual(route.opens, [row(1,1).url]);
      assert.match(detail.textContent, /Episode 2/);
      assert.ok(detail.querySelector('[data-action="refresh-sources"]'));
      if (action === "foreign EOF") assert.ok(detail.querySelector('[data-action="play-stream"]'), detail.textContent);
      else assert.match(detail.textContent, /only sources found are torrents/);
      return;
    }
    assert.equal(video(), first);
    assert.deepEqual(route.opens, [row(1,1).url]);
    route.read = id => [{transportUrl:"a", addonName:"A", streams:[row(+id.at(-1),1)]}];
    if (action === "drawer") drawer(3);
    else await next();
    await flush();
    assert.deepEqual(route.opens, [row(1,1).url, row(action === "drawer" ? 3 : 2,1).url]);
  });
}

for (const mode of ["direct","repaired"]) {
  test("one rapid double Next advances once even after the first copy fails (" + mode + ")", async t => {
    await start(t);
    const now = Date.now();
    let clock = now;
    t.mock.method(Date,"now", () => clock);
    await next();
    assert.equal(video()?.src,row(2,1).url);
    if (mode === "repaired") await fail();
    const mounted = playing();
    assert.equal(mounted.src,row(2,mode === "direct" ? 1 : 2).url);
    clock += 450;
    await next();
    assert.equal(video(),mounted);
    clock += 60;
    await next();
    assert.equal(video()?.src,row(3,1).url);
  });
}

for (const mode of ["Next","drawer","second delay","pause","seek","another pick","Back","changed"]) {
  test("a brief outage after a manual episode choice honours the latest intent (" + mode + ")", async t => {
    const first = await start(t);
    let ready = false;
    route.read = id => [{transportUrl:"a",addonName:"A",streams:ready ? [row(+id.at(-1),1)] : [],
      issue:ready ? undefined : "HTTP 503"}];
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    if (mode === "Next") await next();
    else { drawer(3); await flush(); }
    await waitForRepair(t,1500);
    assert.equal(video(),first);
    if (mode === "pause") first.dispatchEvent(new FakeEvent("pause"));
    if (mode === "seek") {
      first.currentTime = 33;
      first.dispatchEvent(new FakeEvent("seeking"));
    }
    if (mode === "Back") player.close();
    if (mode === "changed") updateSettings({audioLang:"fr"});
    ready = mode !== "second delay";
    if (mode === "another pick") await next();
    await waitForRepair(t,5000);
    if (!ready) {
      await waitForRepair(t,1500);
      ready = true;
      await waitForRepair(t,15000);
    }
    if (["pause","seek","Back","changed"].includes(mode)) {
      assert.deepEqual(route.opens,[row(1,1).url]);
      if (mode === "pause" || mode === "seek") {
        reachEnd(first);
        await flush();
        assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
      }
    } else {
      const target = mode === "Next" || mode === "another pick" ? 2 : 3;
      assert.deepEqual(route.opens,[row(1,1).url,row(target,1).url]);
    }
  });
}

for (const mode of ["replace then seek", "exhaust then finish"]) {
  test("a later end is independent of an old Next retry (" + mode + ")", async t => {
    const first = await start(t);
    let ready = false;
    route.read = id => [{transportUrl:"a",addonName:"A",streams:ready ? [row(+id.at(-1),1)] : [],
      issue:ready ? undefined : "HTTP 503"}];
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    await next();
    await waitForRepair(t,1500);
    if (mode === "replace then seek") {
      drawer(3);
      await flush();
      await waitForRepair(t,1500);
      first.currentTime = 30;
      first.dispatchEvent(new FakeEvent("seeking"));
      first.dispatchEvent(new FakeEvent("seeked"));
      await flush();
    } else {
      for (const delay of [5000,15000,30000]) {
        await waitForRepair(t,delay);
        await waitForRepair(t,1500);
      }
    }
    assert.equal(video(),first);
    reachEnd(first);
    await flush();
    await waitForRepair(t,1500);
    ready = true;
    await waitForRepair(t,5000);
    assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
  });
}

for (const n of [0,1,2]) for (const change of ["size", "language", "rank", "blocked"]) {
  test("a running file checks the live filter after a preference reply: " + n + " " + change, async t => {
    const { maxFileSizeGB, preferredQuality, audioLang, preferredAudioOnly } = getSettings();
    t.after(() => updateSettings({ maxFileSizeGB, preferredQuality, audioLang, preferredAudioOnly }));
    updateSettings({ maxFileSizeGB:0, preferredAudioOnly:false, audioLang:"en" });
    const candidate = recoveryFile(n,"proxy mp4","new");
    await startRepair(t,n,"proxy mp4",() => [candidate]);
    updateSettings(change === "size" ? { maxFileSizeGB:4 } : change === "language" ?
      { preferredAudioOnly:false, audioLang:"de" } : change === "rank" ?
        { preferredQuality:preferredQuality === 720 ? 1080 : 720 } : { maxFileSizeGB:1 });
    await interrupt(300);
    if (change === "blocked") {
      // A lower limit prevents a new selection. An already running Next
      // episode can still reopen its own address, preserving its position.
      assert.equal(route.opens.length,n === 2 ? 3 : 1);
      if (n === 2) {
        assert.equal(video()?.src,recoveryFile(n,"proxy mp4","old").url);
        video().dispatchEvent(new FakeEvent("loadedmetadata"));
        assert.equal(playing().currentTime,300);
      }
    } else assert.equal(video()?.src,candidate.url);
  });
}

for (const mode of ["drawer", "Next", "during lookup", "during retry", "another pick", "Back", "seek", "pause", "lost viewer"]) {
  test("a list outage and a broken playing file keep only the current episode press: " + mode, async t => {
    route.viewer = "one";
    t.after(() => { delete route.viewer; });
    const file = n => recoveryFile(n, "proxy mp4", "old");
    await startRepair(t, 1, "proxy mp4", () => []);
    const first = video();
    let ready = false;
    route.read = id => [{ transportUrl:"a", addonName:"A", streams:ready ? [file(+id.at(-1))] : [],
      issue:ready ? undefined : "HTTP 503" }];
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    if (!mode.startsWith("during")) await interrupt(200);
    if (mode === "Next") await next();
    else { drawer(3); await flush(); }
    if (mode === "during lookup") await interrupt(200);
    await waitForRepair(t,1500);
    if (mode === "during retry") await interrupt(200);
    if (mode === "Back") player.close();
    if (mode === "lost viewer") route.viewer = "other";
    if (mode === "seek") first.dispatchEvent(new FakeEvent("seeking"));
    if (mode === "pause") host.querySelector("#pl-play").click();
    if (mode === "another pick") await next();
    await waitForRepair(t,1500);
    await waitForRepair(t,5000);
    await waitForRepair(t,1500);
    ready = true;
    await waitForRepair(t,15000);
    if (["Back","lost viewer","seek","pause"].includes(mode)) {
      assert.ok(route.opens.every(url => url === file(1).url));
    } else {
      assert.equal(video()?.src,file(mode === "Next" || mode === "another pick" ? 2 : 3).url);
      assert.equal(route.opens.length,2,"repair of the old episode must not take over");
    }
  });
}

for (const entry of ["Watch opening", "Resume opening"]) for (const state of ["retry", "Back", "blocked", "withdrawn", "lost viewer"]) {
  test("retry the original unplayed episode after a masked outage (" + entry + ", " + state + ")", async t => {
    const files = [1,2,3].map(i => listedCopy(1,i,"proxy mp4"));
    const savedMax = getSettings().maxFileSizeGB;
    t.after(() => { delete route.viewer; updateSettings({ maxFileSizeGB:savedMax }); });
    await startCopies(t,1,files,entry,[],"Harbour",{maxFileSizeGB:0});
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    for (const wait of [1500,5000,10000,0]) {
      for (const file of files) {
        assert.equal(video()?.src,file.url);
        await interrupt(0,4,"");
      }
      if (wait) await waitForRepair(t,wait);
    }
    const retry = host.querySelector("#pl-retry-episode");
    assert.equal(retry?.textContent,"Retry this episode");
    const attempts = route.opens.length;
    if (state === "blocked") updateSettings({maxFileSizeGB:0.1});
    if (state === "withdrawn") files.splice(0);
    if (state === "lost viewer") route.viewer = "elsewhere";
    if (state === "Back") player.close();
    retry.click();
    retry.click();
    await flush();
    if (state !== "retry") {
      assert.equal(route.opens.length,attempts);
      return;
    }
    assert.equal(route.opens.length,attempts + 1);
    assert.ok(files.some(file => video()?.src === file.url));
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,entry.startsWith("Resume") ? 120 : 0);
  });
}

for (const action of ["Previous","panel","Next","end","repair","replace source","replace catalogue","switch viewer","add only"]) {
  test("a mounted episode keeps just its own installations across a library refresh: " + action, async t => {
    const { installedUrls } = await import("./store.ts");
    const base = "vortx.web.addons.v1", saved = localStorage.getItem(base);
    const provider = (id,resources) => ({transportUrl:"https://"+id+".invalid/manifest.json",manifest:{id,name:id,resources}});
    const catalogue = route.catalogue = provider("catalogue",["meta"]);
    const source = provider("original",["stream"]), extra = provider("extra",["stream"]);
    const initially = route.providers = [catalogue,source,...(action === "add only" ? [] : [extra])];
    const sync = providers => {
      localStorage.setItem(base,JSON.stringify(providers.map(p => p.transportUrl)));
      window.dispatchEvent(new CustomEvent("vortx:addons-changed",{detail:{libraryOnly:false}}));
    };
    t.after(() => {
      delete route.providers;
      delete route.catalogue;
      delete route.viewer;
      if (saved === null) localStorage.removeItem(base); else localStorage.setItem(base,saved);
      window.dispatchEvent(new Event("vortx:addons-changed"));
    });
    sync(initially);
    assert.ok(installedUrls().includes(source.transportUrl));
    const file = (e,i) => recoveryFile(e,"proxy mp4","copy"+i);
    const serve = (id,opts) => [{transportUrl:source.transportUrl,addonName:"original",streams:[file(+id.at(-1),opts.refind ? 2 : 1)]}];
    const original = await start(t,file,{},"Episode 1",false,playing,serve,2);
    const {browse} = route.session;
    assert.equal(browse.previous()?.episode,1);
    assert.equal(browse.episodes().length,3);
    if (action === "switch viewer") route.viewer = "changed";
    if (action === "add only") sync([...initially,extra]);
    else {
      const removed = action === "replace source" ? source : action === "replace catalogue" ? catalogue : extra;
      sync(initially.filter(addon => addon !== removed));
      sync(initially);
    }
    await flush();
    if (action.startsWith("replace") || action === "switch viewer") {
      assert.equal(browse.episodes().length,0);
      assert.equal(browse.previous(),undefined);
      if (video() === original) await interrupt(200);
      assert.equal(route.opens.length,1);
      return;
    }
    assert.equal(browse.episodes().length,3);
    if (action !== "add only") assert.deepEqual(browse.sources(original.src),[]);
    if (action === "repair") {
      t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
      await interrupt(200);
      assert.equal(video()?.src,file(2,2).url);
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,5000);
      assert.equal(route.opens.length,3);
      assert.equal(video()?.src,file(2,2).url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,200);
      assert.equal(browse.previous()?.episode,1);
      return;
    }
    if (action === "Previous") browse.play(browse.previous());
    else if (action === "Next") await next();
    else if (action === "end") reachEnd(original);
    else drawer(3);
    await flush();
    assert.equal(video()?.src,file(action === "Previous"?1:3,1).url);
  });
}

for (const n of [0,1]) for (const status of [401,403,0]) {
  test("an unreadable renewed address keeps the other admitted file " + [n,status], async t => {
    const files = [listedCopy(n,1,"proxy mp4"),listedCopy(n,2,"proxy mp4")];
    await startCopies(t,n,files);
    const fresh = recoveryFile(n,"proxy mp4","fresh");
    const reads = [];
    route.read = id => {
      reads.push(id);
      return [{transportUrl:"a",addonName:"A",streams:[fresh]}];
    };
    await interrupt(301,2,"PipelineStatus::PIPELINE_ERROR_READ: FFmpegDemuxer: data source error");
    assert.equal(video()?.src,fresh.url);
    await interrupt(0,4,status ? "HTTP " + status : "");
    assert.equal(video()?.src,files[1].url);
    assert.equal(reads.length,1);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,301);
  });
}

for (const n of [0,1]) for (const change of ["profile","hide","Back"]) {
  test("an unreadable renewed address cannot revive a stale copy " + [n,change], async t => {
    const files = [listedCopy(n,1,"proxy mp4"),listedCopy(n,2,"proxy mp4")];
    await startCopies(t,n,files);
    const fresh = recoveryFile(n,"proxy mp4","fresh");
    route.read = () => [{transportUrl:"a",addonName:"A",streams:[fresh]}];
    await interrupt(301,2,"network read failed");
    assert.equal(video()?.src,fresh.url);
    const before = route.opens.length;
    const pending = video();
    t.after(() => { delete route.viewer; });
    if (change === "profile") route.viewer = "different";
    if (change === "hide") files.pop();
    if (change === "Back") player.close();
    pending.error = {code:4,message:""};
    pending.dispatchEvent(new FakeEvent("error"));
    await flush();
    assert.equal(route.opens.length,before);
  });
}

for (const n of [0,1,2]) for (const status of [401,403]) for (const state of ["copy","only","changed viewer","same address","denied list","switch during request","unlisted","Back","protected"]) {
  test("a refused running file keeps the spot and retires that address: " + [n,status,state], async t => {
    const files = [listedCopy(n,1,"proxy mp4"),listedCopy(n,2,"proxy mp4")];
    if (state !== "copy" && state !== "unlisted") files.pop();
    await startCopies(t,n,files);
    const before = route.opens.length;
    const original = video();
    if (state === "unlisted") files.pop();
    if (state === "protected") original.mediaKeys = {};
    const reads = [];
    const fresh = recoveryFile(n,"proxy mp4","fresh");
    let resolve;
    route.read = id => {
      reads.push(id);
      if (state === "switch during request") return new Promise(done => { resolve = done; });
      if (state === "denied list") return [{transportUrl:"a",addonName:"A",streams:[],issue:"HTTP 401"}];
      return [{transportUrl:"a",addonName:"A",streams:state === "same address" ? files : [fresh]}];
    };
    await interrupt(301,status === 401 ? 2 : 4,"HTTP " + status);
    assert.deepEqual(reads,[],"no automatic provider call on a file refusal");
    if (state === "copy") {
      assert.equal(route.opens.length,before+1);
      assert.equal(video()?.src,files[1].url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,301);
      return;
    }
    assert.equal(route.opens.length,before);
    if (state === "protected" || state === "unlisted") return;
    const retry = host.querySelector("#pl-retry-episode");
    assert.equal(retry?.textContent,n ? "Retry this episode":"Retry this movie");
    assert.equal(player.isPlayerOpen(),true);
    t.after(() => { delete route.viewer; });
    if (state === "changed viewer") route.viewer = "new";
    if (state === "Back") player.close();
    retry.click();
    retry.click();
    await flush();
    if (state === "changed viewer" || state === "Back") {
      assert.equal(route.opens.length,before);
      assert.deepEqual(reads,[]);
      return;
    }
    assert.equal(reads.length,1);
    if (state === "switch during request") {
      route.viewer = "new";
      resolve([{transportUrl:"a", addonName:"A",streams:[fresh]}]);
      await flush();
    }
    if (state !== "only") {
      assert.equal(route.opens.length,before);
      assert.ok(player.isPlayerOpen());
      return;
    }
    assert.equal(route.opens.length,before+1);
    assert.equal(video()?.src,fresh.url);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,301);
  });
}

for (const mode of ["finished", "manual"]) {
  test("a refreshed grid before opening episode one still advances on " + mode, async t => {
    const { installedUrls } = await import("./store.ts");
    const catalogue = route.catalogue = { transportUrl:installedUrls()[0],manifest:{id:"meta",name:"Meta",resources:["meta","stream"]} };
    route.providers = [catalogue];
    t.after(() => { delete route.providers; delete route.catalogue; });
    const serve = async id => [{ transportUrl:catalogue.transportUrl, addonName:"Meta", streams:[row(+id.at(-1),1)] }];
    const first = await start(t,row,{},"Episode 1",false,playing,serve,1,() => {
      window.dispatchEvent(new Event("vortx:addons-changed"));
    });
    if (mode === "manual") await next();
    else reachEnd(first);
    await flush();
    assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
  });
}

test("the first local episode press survives a refreshed listing grant while sources are loading", async t => {
  const { retainSyncedEpisode } = await import("../views/detail.ts");
  const { installedUrls } = await import("./store.ts");
  const catalogue = route.catalogue = { transportUrl:installedUrls()[0],manifest:{id:"meta",name:"Meta",resources:["meta","stream"]} };
  route.providers = [catalogue];
  t.after(() => { delete route.providers; delete route.catalogue; });
  let reads = 0;
  const serve = async (id, opts) => {
    if (id === "tt7:1:2") return [{ transportUrl:catalogue.transportUrl, addonName:"Meta", streams:[row(2,1)] }];
    assert.equal(id,"tt7:1:1");
    if (++reads === 1) {
      await Promise.resolve();
      window.dispatchEvent(new Event("vortx:addons-changed"));
      assert.equal(opts.current(),false);
      assert.equal(retainSyncedEpisode("series","tt7",route.providers),true);
      return [{ transportUrl:catalogue.transportUrl, addonName:"Meta", streams:[row(1,9)] }];
    }
    return [{ transportUrl:catalogue.transportUrl, addonName:"Meta", streams:[row(1,1)] }];
  };
  await start(t,row,{},"Episode 1",false,playing,serve);
  assert.equal(reads,2);
  assert.deepEqual(route.opens,[row(1,1).url]);
  reachEnd(video());
  await flush();
  assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
});

test("Back keeps Watch for the open episode after an add-on is installed during playback", async t => {
  const { retainSyncedEpisode } = await import("../views/detail.ts");
  const provider = transportUrl => ({ transportUrl, manifest:{ id:transportUrl, resources:["meta","stream"] } });
  const [a, b, c] = ["a", "b", "c"].map(provider);
  route.providers = [a,b];
  t.after(() => { delete route.providers; });
  await start(t);
  player.close();
  assert.equal(retainSyncedEpisode("series","tt7",[b,a,c]),false, "reordered");
  assert.equal(retainSyncedEpisode("series","tt7",[a,a,b]),false, "ambiguous");
  assert.equal(retainSyncedEpisode("series","tt7",[a,c]),false, "removed");
  assert.equal(retainSyncedEpisode("series","tt7",[a,{...b,manifest:{}},c]),false, "manifest changed");
  route.providers = [a,c,b];
  assert.ok(retainSyncedEpisode("series","tt7",route.providers));
  await flush();
  assert.ok(detail.querySelector('[data-action="play-best"]'));
  assert.equal(route.opens.length,1,"sync never starts playback");
});

test("a same-viewer refresh can retain the open episode on Back from playback", async t => {
  const { retainSyncedEpisode } = await import("../views/detail.ts");
  await start(t);
  player.close();
  assert.equal(retainSyncedEpisode("series","tt7",[]),true);
  assert.equal(retainSyncedEpisode("series","tt8",[]),false);
  assert.equal(retainSyncedEpisode("series","tt7",[{ transportUrl:"another", manifest:{} }]),false);
  assert.equal(retainSyncedEpisode("movie","tt7",[]),false);
  closeDetail();
  assert.equal(retainSyncedEpisode("series","tt7",[]),false);
});

test("one rapid Next press crossing automatic EOF does not skip the incoming episode", async t => {
  const first = await start(t);
  let clock = Date.now();
  t.mock.method(Date,"now", () => clock);
  reachEnd(first);
  await flush();
  const second = playing();
  assert.equal(second.src,row(2,1).url);
  clock += 450;
  await next();
  assert.equal(video(),second);
  clock += 950;
  await next();
  assert.equal(video()?.src,row(3,1).url);
});

test("a missed Next during startup leaves the incoming episode mounted", async t => {
  await start(t);
  let clock = Date.now();
  t.mock.method(Date,"now", () => clock);
  await next();
  const second = video();
  assert.equal(second.src,row(2,1).url);
  clock += 1200;
  route.read = () => [{transportUrl:"a",addonName:"A",streams:[], issue:"HTTP 403"}];
  await next();
  assert.equal(video(),second);
  playing();
  route.read = () => [{transportUrl:"a",addonName:"A",streams:[row(3,1)]}];
  reachEnd(second);
  await flush();
  assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url,row(3,1).url]);
});

for (const issue of [undefined,"No sources"]) {
  test("an empty listing at EOF can refill without another user action (" + issue + ")", async t => {
    const first = await start(t);
    let ready = false;
    route.read = () => [{transportUrl:"a",addonName:"A",streams:ready ? [row(2,1)] : [],
      issue:ready ? undefined : issue}];
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    reachEnd(first);
    await flush();
    assert.equal(video(),first);
    ready = true;
    await waitForRepair(t,5000);
    assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
  });
}

for (const mode of ["recover","twice","Back","replay","changed","no autoplay","exhaust","exhaust then retry","exhaust manual then retry","exhaust drawer then retry","not temporary","denied then retry","manual","offline"]) {
  test("a temporary list refusal at EOF waits for the same viewer (" + mode + ")", async t => {
    const online = connectionForNext(t);
    if (mode === "denied then retry") {
      route.providers = ["a","b"].map(transportUrl => ({ transportUrl, manifest:{ id:transportUrl, resources:["stream"] } }));
      t.after(() => { delete route.providers; });
    }
    const first = await start(t);
    const { viewerLocal } = await import("./viewerLocal.ts");
    const { key } = viewerLocal("up-next");
    const original = localStorage.getItem(key);
    t.after(() => original === null ? localStorage.removeItem(key) : localStorage.setItem(key, original));
    let refusal = true;
    const reads = [];
    route.read = id => {
      reads.push(id);
      return [{transportUrl:"a",addonName:"A",streams:refusal ? [] : [row(+id.at(-1),1)],
        issue:refusal ? mode === "not temporary" || mode === "denied then retry" ? "HTTP 403" : "HTTP 503" : undefined}];
    };
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    const target = mode === "exhaust drawer then retry" ? 3 : 2;
    if (target === 3) { drawer(target); await flush(); }
    if (mode === "manual" || mode === "exhaust manual then retry") await next();
    if (mode !== "manual") { reachEnd(first); await flush(); }
    await waitForRepair(t,1500);
    const denied = mode === "not temporary" || mode === "denied then retry";
    if (!denied) assert.equal(video(),first);
    const cycle = reads.length;
    assert.ok(cycle > 0);
    if (mode === "Back") player.close();
    if (mode === "changed") updateSettings({audioLang:"fr"});
    if (mode === "no autoplay") localStorage.setItem(key,JSON.stringify({
      autoplay:false,title:true,description:true,artwork:true,countdown:true,compact:false,
    }));
    if (mode === "offline") await online(false);
    if (mode === "replay") {
      Object.assign(first,{ended:false,currentTime:12});
      first.dispatchEvent(new FakeEvent("seeking"));
      first.dispatchEvent(new FakeEvent("seeked"));
      await flush();
    }
    const exhaust = mode.startsWith("exhaust");
    refusal = mode === "twice" || exhaust;
    await waitForRepair(t,4999);
    assert.equal(reads.length,cycle);
    await waitForRepair(t,1);
    if (mode === "offline") {
      assert.equal(reads.length,cycle);
      await online(true);
    }
    if (mode === "twice" || exhaust) {
      await waitForRepair(t,1500);
      assert.equal(reads.length,cycle * 2);
      refusal = exhaust;
      await waitForRepair(t,15000);
    }
    if (exhaust) {
      await waitForRepair(t,1500);
      await waitForRepair(t,30000);
      await waitForRepair(t,1500);
      await waitForRepair(t,60000);
      assert.equal(reads.length,cycle * 4);
    }
    if (exhaust || denied) {
      assert.ok(!video());
      assert.match(detail.textContent,new RegExp("Episode " + target));
      if (mode === "denied then retry") {
        const { retainSyncedEpisode } = await import("../views/detail.ts");
        assert.equal(retainSyncedEpisode("series","tt7", route.providers.toReversed()), true,
          "a harmless provider reorder keeps the episode's Retry control after automatic advance");
        assert.equal(retainSyncedEpisode("series","tt7", [route.providers[1],route.providers[1]]), false);
        assert.equal(retainSyncedEpisode("series","tt7", [route.providers[0],{ transportUrl:"b",manifest:{} }]), false);
      }
      assert.deepEqual(route.opens,[row(1,1).url]);
      const retry = detail.querySelector('[data-action="refresh-sources"]');
      assert.ok(retry);
      const requests = reads.length;
      reachEnd(first);
      await flush();
      assert.equal(reads.length,requests,"a duplicate EOF cannot rearm retries");
      if (mode.endsWith("then retry")) {
        refusal = false;
        await handleDetailClick(retry);
        await flush();
        assert.ok(reads.length > requests);
        const play = detail.querySelector('[data-action="play-stream"]') ?? detail.querySelector('[data-action="play-best"]');
        assert.ok(play, detail.textContent);
        await handleDetailClick(play);
        await flush();
        assert.deepEqual(route.opens,[row(1,1).url,row(target,1).url]);
      }
      return;
    } else if (mode === "replay") {
      assert.equal(reads.length,cycle);
      reachEnd(first);
      await flush();
    } else if (["Back","changed","no autoplay"].includes(mode)) {
      assert.equal(reads.length,cycle);
      assert.deepEqual(route.opens,[row(1,1).url]);
      return;
    }
    assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
  });
}

for (const mode of ["running","running wait","opening","rated","Back","denied"]) {
  test("a broken file remains recoverable through a failed Next (" + mode + ")", async t => {
    const first = listedCopy(1,1);
    await startCopies(t,1,[first],mode === "opening" ? "Watch opening" : "Watch");
    const reads = [];
    let available = false;
    route.read = id => {
      reads.push(id);
      if (id.endsWith(":1")) return [{transportUrl:"a",addonName:"A",streams:[first]}];
      if (available) return [{transportUrl:"a",addonName:"A",streams:[listedCopy(2,1)]}];
      return [{transportUrl:"a",addonName:"A",streams:[],issue:mode === "rated" ? "HTTP 429" : "HTTP 503"},
        {transportUrl:"b",addonName:"B",streams:[]}];
    };
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    if (mode !== "rated") {
      await interrupt(mode === "opening" ? 0 : 272,mode === "opening" ? 4 : 2,mode === "denied" ? "HTTP 403" : "HTTP 503");
      if (mode === "denied") {
        assert.equal(route.opens.length,1);
        return;
      }
    }
    if (mode === "running wait") {
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,4100);
    }
    await next();
    await waitForRepair(t,1500);
    if (mode === "Back") player.close();
    await waitForRepair(t,5000);
    if (mode === "rated") {
      assert.equal(reads.filter(id => id.endsWith(":2")).length,3);
      assert.equal(video()?.src,first.url);
      available = true;
      await waitForRepair(t,25000);
      assert.equal(video()?.src,listedCopy(2,1).url);
    } else if (mode !== "Back") {
      if (mode !== "running") {
        assert.equal(route.opens.length,mode === "running wait" ? 2 : 1);
        for (const delay of [1500,15000,1500,30000,1500]) await waitForRepair(t,delay);
      }
      assert.equal(video()?.src,first.url);
      assert.equal(route.opens.length,mode === "running wait" ? 3 : 2);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      available = true;
      assert.equal(playing().currentTime,mode === "opening" ? 0 : 272);
      if (mode === "running") {
        await flush();
        assert.equal(video()?.src,listedCopy(2,1).url);
      }
    }
  });
}

for (const n of [1,2]) {
  test("an opening success gets a running recovery window (" + n + ")", async t => {
    const first = listedCopy(1,1), file = listedCopy(n,1);
    await startCopies(t,1,[first], n === 1 ? "Watch opening" : "Watch");
    route.read = () => [{transportUrl:"a",addonName:"A",streams:[file]}];
    if (n === 2) await next();
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    for (const delay of [1500,5000,10000]) {
      await interrupt(0,4,"HTTP 503");
      await waitForRepair(t,delay);
    }
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    const recovered = playing();
    await interrupt(6,2,"HTTP 503");
    await waitForRepair(t,5000);
    assert.ok(video() && video() !== recovered);
    video().dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,6);
    assert.equal(video().src,file.url);
  });
}

for (const seconds of [1,4]) for (const back of [false,true]) {
  test("a deliberate jump into the final seconds survives an interrupted read (" + seconds + ", " + back + ")", async t => {
    const serve = id => [{transportUrl:"a",addonName:"A",streams:[row(+id.at(-1),1)]}];
    await start(t,row,{},undefined,false,playing,serve);
    await next();
    const second = playing();
    const target = second.duration - seconds;
    second.currentTime = target - 10;
    second.dispatchEvent(new FakeEvent("timeupdate"));
    t.mock.timers.enable({apis:["Date","setTimeout"],now:Date.now()});
    host.querySelector("#pl-ff").click();
    assert.equal(second.currentTime,target);
    second.seeking = true;
    second.dispatchEvent(new FakeEvent("seeking"));
    await interrupt(target - 10,2,"HTTP 503");
    if (back) player.close();
    await waitForRepair(t,5000);
    const replacement = video();
    if (back) {
      assert.equal(route.opens.includes(row(3,1).url),false);
      return;
    }
    assert.equal(replacement?.src,row(2,1).url);
    assert.ok(replacement !== second);
    replacement.dispatchEvent(new FakeEvent("loadedmetadata"));
    assert.equal(playing().currentTime,target);
    assert.equal(route.opens.includes(row(3,1).url),false);
    reachEnd(replacement);
    reachEnd(replacement);
    await flush();
    assert.equal(route.opens.filter(url => url === row(3,1).url).length,1);
  });
}

for (const action of ["seek","play","press Next","automatic"]) {
  test("offline EOF respects a viewer who replayed the episode before reconnecting (" + action + ")", async t => {
    const online = connectionForNext(t);
    route.progress = [];
    t.after(() => { delete route.progress; });
    const first = await start(t);
    await online(false);
    reachEnd(first);
    await flush();
    assert.equal(video(),first);
    first.ended = false;
    first.currentTime = 17;
    first.dispatchEvent(new FakeEvent(action === "play" ? "playing" : "seeking"));
    first.dispatchEvent(new FakeEvent("seeked"));
    first.dispatchEvent(new FakeEvent("timeupdate"));
    await flush();
    if (action === "press Next") await next();
    await online(true);
    await flush();
    if (action === "press Next") {
      assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
      return;
    }
    assert.equal(video(),first);
    assert.deepEqual(route.opens,[row(1,1).url]);
    if (action === "automatic") {
      reachEnd(first);
      reachEnd(first);
      await flush();
      assert.deepEqual(route.opens,[row(1,1).url,row(2,1).url]);
    }
  });
}

test("a later audio choice updates the saved file preference without a player remount", async t => {
  let now = Date.now();
  t.mock.method(Date,"now",() => now);
  route.keys = [];
  route.providers = [{transportUrl:"a",manifest:{id:"a",name:"A",resources:["stream"]}}];
  t.after(() => { delete route.keys; delete route.providers; });
  const first = await start(t,row,{preferredAudioOnly:false},undefined,false,() => {
    const item = video();
    item.audioTracks = [{enabled:true,language:"en"},{enabled:false,language:"ja"}];
    item.dispatchEvent(new FakeEvent("loadedmetadata"));
    return playing();
  });
  const checkpoint = seconds => {
    now += 6000;
    first.currentTime = seconds;
    first.dispatchEvent(new FakeEvent("timeupdate"));
    return route.keys.at(-1);
  };
  const english = checkpoint(61);
  assert.ok(english);
  assert.equal(checkpoint(68),english);
  host.querySelector("#pl-settings-btn").click();
  host.querySelector('[data-action="player-audio"][data-value="1"]').click();
  assert.equal(first.audioTracks[1].enabled,true);
  const japanese = checkpoint(81);
  assert.ok(japanese);
  assert.notEqual(japanese,english);
  assert.equal(japanese.split(":")[0],english.split(":")[0]);
  assert.equal(checkpoint(94),japanese);
});
