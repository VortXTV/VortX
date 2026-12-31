import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Exercise the real Detail -> play -> failure -> sibling -> next episode path.
// Only the add-on response, account storage and browser media device are simulated.
const route = globalThis.episodeRoute = {};
const store = `export const installedUrls=()=>globalThis.episodeRoute.providers?.map(a=>a.transportUrl) ?? [], captureProgressAdmission=()=>()=>true,
  recordProgress=(_,at,duration)=>globalThis.episodeRoute.progress?.push([at,duration]), cwPosition=()=>0, completedMovieIds=()=>null, completedEpisodeIds=()=>new Set(),
  cwProgressForEpisodes=ids=>ids.map(()=>0), cwResumeId=()=>null, inLibrary=()=>false, toggleLibrary=()=>{},
  hasNativeAccountProjection=()=>false, canEditAccountWatchlist=()=>false, inAccountWatchlist=()=>false, setAccountWatchlist=()=>false;`;
const detailMocks = {
  "../lib/addon": `export const fetchMeta=async()=>globalThis.episodeRoute.meta, fetchSimilar=async()=>[],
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
async function start(t, member = row, settings = {}, firstTitle = "Episode 1", manual = false) {
  resetBingeStreak();
  updateSettings({ audioLang:"en", preferredAudioOnly:true, onlineSkipSuggestions:false, stillWatchingPrompt:false, ...settings });
  route.opens = [];
  route.meta = { id:"tt7", type:"series", name:"Harbour", videos:[1, 2, 3].map(n =>
    ({ id:"tt7:1:" + n, season:1, episode:n, title:n === 1 ? firstTitle : "Episode " + n })) };
  route.read = (id, opts) => {
    const n = +id.at(-1);
    const streams = n === 2 ? [1, 2, 3].map(i => member(n, i)) : [member(n, opts.refind ? 2 : 1)];
    return [{ transportUrl:"a", addonName:"A", streams }, { transportUrl:"b", addonName:"B", streams:[member(n, 9)] }];
  };
  t.after(() => { player.close(); closeDetail(); });
  await openDetail(detail, route.providers ?? [], "series", "tt7");
  const button = document.createElement("button");
  button.setAttribute("data-action", "open-episode");
  button.setAttribute("data-video-id", "tt7:1:1");
  await handleDetailClick(button);
  await flush();
  if (manual) {
    await handleDetailClick(detail.querySelector('[data-action="toggle-sources"]'));
    await flush();
  }
  await handleDetailClick(detail.querySelector(manual ?
    '[data-action="play-stream"][data-base="a"][data-index="0"]' : '[data-action="play-best"]'));
  await flush();
  assert.equal(video()?.src, member(1, 1).url);
  return playing();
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
      const old = await interrupt(300);
      assert.deepEqual(reads,[n]);
      assert.notEqual(video(),old);
      assert.equal(video()?.src,candidate.url);
      video().dispatchEvent(new FakeEvent("loadedmetadata"));
      assert.equal(playing().currentTime,300);
      assert.equal(player.isPlayerOpen(),true);
      if (n !== 2 && action === "same") {
        const before = route.opens.length;
        await interrupt(301);
        assert.equal(route.opens.length,before);
        assert.equal(player.isPlayerOpen(),false,"an immediate second failure exhausts the retry");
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

for (const change of ["sample","other audio","access denied","unknown format","disabled","another group","duplicate"]) {
  test("an unchanged proxy needs a confirmed network retry (" + change + ")", async t => {
    const candidate = recoveryFile(1,"proxy mkv","old");
    if (change === "sample") candidate.title = "Sample";
    if (change === "other audio") candidate.description = "Audio: French";
    if (change === "another group") candidate.behaviorHints.bingeGroup = "other";
    if (change === "disabled") candidate.behaviorHints.notWebReady = true;
    await startRepair(t,1,"proxy mkv",() => change === "duplicate" ? [candidate,{...candidate}] : [candidate]);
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
    await interrupt(300);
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
      host.querySelector("#up-next-play").click();
      await flush();
      assert.equal(video()?.src,recoveryFile(n + 1,"proxy mkv","old").url);
    }
  });
}
for (const n of [1,2]) for (const action of ["Back","Next","Retry"]) {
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
    const reads = await startRepair(t,n,kind,() => []);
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
    if (n === 2) {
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
    if (action === "Back") player.close();
    else if (action === "Next") host.querySelector("#up-next-play").click();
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
      assert.equal(route.opens.length,1);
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
    assert.equal(player.isPlayerOpen(),!rejected);
    if (rejected) return;
    assert.equal(video()?.paused,false);
    if (mode.endsWith("late inventory")) {
      video().audioTracks = [{enabled:true,language:"fr",kind:"main"}];
      playing();
    }
    if (mode === "use available track") assert.equal(video().audioTracks[1].enabled,true);
    assert.equal(getSettings().audioLang,"en");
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
