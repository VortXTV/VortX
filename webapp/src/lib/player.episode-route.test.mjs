import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Exercise the real Detail -> play -> failure -> sibling -> next episode path.
// Only the add-on response, account storage and browser media device are simulated.
const route = globalThis.episodeRoute = {};
const store = `export const installedUrls=()=>globalThis.episodeRoute.providers?.map(a=>a.transportUrl) ?? [], captureProgressAdmission=()=>()=>true,
  recordProgress=(_,at,duration)=>globalThis.episodeRoute.progress?.push([at,duration]), cwPosition=id=>globalThis.episodeRoute.saved?.[id] ?? 0, completedMovieIds=()=>null, completedEpisodeIds=()=>new Set(),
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
async function start(t, member = row, settings = {}, firstTitle = "Episode 1", manual = false, frame = playing, serve) {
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
  return frame();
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
        // An E02 reached through Next still needs its original episode chain.
        if (n === 2 || (kind !== "playback mp4" && kind !== "direct mp4")) {
          assert.ok(!route.opens.includes(fresh.url));
          return;
        }
        assert.deepEqual(route.opens,[initial(1).url,fresh.url]);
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
    await interrupt(395,shape === "no size decode" ? 3 : 2,shape === "no size denied" ? "403" : "");
    if (shape !== "no size" && shape !== "duplicate") {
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

for (const mode of ["network","decode","autoplay off","countdown off","unavailable","no opening","waiting","story",
  "changed story","Stay","Retry","Play next","Back","keyboard","hidden","changed preference","stale row","retired detail",
  "stale metadata","other release first","access denied","page exit","pointer","stale link","changed source","offline",
  "still watching","outside window","no preload permission"]) {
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
      const groups = [{transportUrl:"a",addonName:"A",streams:id === "tt7:1:2" ? [next] : mode === "Retry" ? [row(1,4)] : []}];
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
      await tick(9);
      assert.equal(time.textContent,"1s");
    } else assert.equal(time.hidden,true);
    assert.deepEqual(route.progress,[]);
    assert.equal(route.opens.length,1);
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
      const advance = ["network","decode","Play next","other release first"].includes(mode);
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
      assert.notEqual(video(),v);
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
