import { Storage } from "./auth-adoption.fixtures.mjs";
import test, { afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, keydown } from "./fixtures/fakeDom.mjs";

// Exercise the real Detail, torrent lane, link parser and native player. All shell effects are local fakes.
const fixture = globalThis.__nativeWeb = {};
const mocks = {
  "../lib/addon": `export const fetchMeta=async (_,type,id)=>f.metadata??({type,id,name:id,videos:type==="series"?
    [1,2,3].map(episode=>({id:id+":1:"+episode,season:1,episode,title:"Part "+episode})):undefined});
    export const fetchStreams=(_,type,id)=>{f.requests.push(id);return f.rows(id)};
    export const fetchSimilar=async()=>[]; export const fetchSubtitles=async()=>[];`,
  "../lib/player": `export const currentPlayToken=()=>f.token; export const setSkipSegments=()=>{};
    export const close=()=>f.closePlayer();export const isPlayerOpen=()=>!f.player.classList.contains("hidden");
    export const play=async(url,title,options)=>{f.token++;f.web.push({url,options});f.player.classList.remove("hidden");
      f.player.innerHTML="<div>Web playback</div>";};`,
  "../lib/profiles": `export const activeProfile=()=>f.profile;`,
  "../lib/store": `export const installedUrls=()=>[];
    export const captureProgressAdmission=()=>{const a=f.account;return ()=>a===f.account};
    export const cwPosition=()=>f.resume; export const cwProgress=()=>0;export const cwResumeId=()=>null;
    export const inLibrary=()=>false;export const toggleLibrary=()=>{};export const hasNativeAccountProjection=()=>false;
    export const canEditAccountWatchlist=()=>false;export const inAccountWatchlist=()=>false;export const setAccountWatchlist=()=>false;`,
  "../lib/settings": `export const getSettings=()=>({useAddonOrder:true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en",preferredQuality:0});
    export const updateSettings=()=>{};`,
  "../lib/trailer": `export const resolveBackendTrailer=async()=>null;export const userTrailerLang=()=>"en";`,
  "../lib/skip": `export const fetchSkipSegments=async()=>[];`,
  "./board": `export const posterCard=()=>"";`,
};
const tvMocks = {
  "./player": mocks["../lib/player"] + "export const dismissPlayerSurface=()=>false;",
  "./playerControls": "export const hidePlayerControls=()=>false;",
};
const nativeMocks = {
  "./store": `export const captureProgressAdmission=()=>{const a=f.account;return ()=>a===f.account};
    export const recordProgress=(item,t,d,admitted)=>{if(admitted())f.recorded.push(item.resumeId)};
    export const cwPosition=()=>f.resume;`,
  "./settings": `export const getSettings=()=>({timeLabelMode:"total",showClock:false});
    export const onSettingsChange=()=>()=>{};export const updateSettings=()=>{};`,
  "./dom": `export const el=()=>f.player;export const escapeHtml=String;`,
};
registerHooks({ resolve(specifier, context, next) {
  const src = context.parentURL?.endsWith("/views/detail.ts") ? mocks[specifier] :
    context.parentURL?.endsWith("/lib/tvnav.ts") ? tvMocks[specifier] :
    context.parentURL?.endsWith("/lib/nativePlayer.ts") ? nativeMocks[specifier] : null;
  if (src) return {url:"data:text/javascript,"+encodeURIComponent("const f=globalThis.__nativeWeb;"+src),shortCircuit:true};
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return {url:new URL(specifier+".ts",context.parentURL).href,shortCircuit:true};
  }
  return next(specifier,context);
} });
globalThis.HTMLElement=class extends EventTarget {};
const {document, FakeElement} = createFakeDom({Base:globalThis.HTMLElement});
globalThis.document=document;
// Give the real provider-order check an empty guest tab, distinct from blocked storage.
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.location={hash:"#/",href:"https://web.vortx.tv/",origin:"https://web.vortx.tv"};
globalThis.history={replaceState(_s,_t,url){fixture.addresses.push(url);location.hash=url;}};
const {openDetail,closeDetail,handleDetailClick}=await import("../views/detail.ts");
const native=await import("./nativePlayer.ts");
const desktop=await import("./desktop.ts");
const torrent={name:"Release 1080p",infoHash:"a".repeat(40),fileIdx:1,behaviorHints:{bingeGroup:"edition"}};
const direct={name:"Release 1080p",url:"https://media.invalid/a"};
const rows=(stream=torrent)=>[{addonName:"A",transportUrl:"a",streams:[stream]}];
const flush=()=>new Promise(resolve=>setImmediate(resolve));
const timers=new Map();
const real={setInterval,clearInterval,fetch: globalThis.fetch};
const later=()=>{let release;const promise=new Promise(r=>{release=r});return {release,promise};};
function element() {
  const el=document.createElement("div");
  document.body.appendChild(el);
  return el;
}
async function open(hash="#/watch/series/tt9?s=1&e=1") {
  location.hash=hash;
  const series=hash.includes("series/");
  await openDetail(fixture.detail,[],series?"series":"movie",series?"tt9":"tt5");
  await flush();
}
async function setup(hash) {
  const f=fixture;
  Object.assign(f,{player:element(),detail:element(),profile:{id:"A",nativeBinding:"a"},account:1,token:0,
    metadata:null,creates:[],commands:[],urls:[],starts:[],addresses:[],requests:[],web:[],recorded:[],resume:75,rows:async()=>rows(),
    progress:null,status:"playing",delayed:null,failed:false,stopped:false,pause:null,manifest:null});
  f.player.id = "player";
  f.player.classList.add("hidden");
  f.closePlayer = () => {
    if (desktop.nativePlaybackOwned()) native.releaseNative();
    f.token++;
    f.player.innerHTML = "";
    f.player.classList.add("hidden");
  };
  globalThis.setInterval=(callback,delay)=>{timers.set(callback,delay);return callback;};
  globalThis.clearInterval=id=>timers.delete(id);
  globalThis.fetch=async (url,init)=>{
    f.creates.push(url);
    assert.match(String(url),/^http:\/\/127\.0\.0\.1:49152\/a{40}\/create$/);
    assert.equal(init.method,"POST");
    assert.equal(init.redirect,"error");
    assert.equal(init.credentials,"omit");
    const number = Number(f.requests.at(-1)?.split(":").at(-1)) || 1;
    const name = "Title.S01E" + String(number).padStart(2,"0") + ".mkv";
    const file = {name,path:"Season 1/"+name,length:1000,offset:0};
    const expected = {infoHash:torrent.infoHash,files:[{...file,path:"First/"+name},{...file,offset:1000}]};
    const response = f.manifest ? await f.manifest(expected, init.signal) : new Response(JSON.stringify(expected));
    if (!response.url) Object.defineProperty(response,"url",{value:String(url)});
    return response;
  };
  globalThis.__TAURI__={core:{invoke:async(command,args)=>{
    f.commands.push(command);
    if(command==="mpv_seek_relative")f.seek=args.seconds;
    if(command==="mpv_play")f.urls.push(args.url);
    if(command==="server_base_url")return "http://127.0.0.1:49152";
    if(command==="mpv_play"){f.starts.push(args.start);if(f.failed)throw new Error("fixture");}
    if(command==="mpv_status")return {state:f.status};
    if(command==="mpv_set_paused" && f.pause)await f.pause.promise;
    if(command==="mpv_stop"&&f.delayed){f.stopped=true;await f.delayed.promise;}
  }},event:{listen:async(_name,fn)=>{f.progress=fn;return()=>{if(f.progress===fn)f.progress=null;};}}};
  assert.equal(await desktop.primeTorrentServer(),true);
  await open(hash);
  return f;
}
async function press(selector='[data-action="play-best"]') {
  const button=fixture.detail.querySelector(selector);
  assert.ok(button,selector);
  await handleDetailClick(button);
  await flush();
}
async function finish() {
  const f=fixture;
  f.progress({payload:{positionMs:98000,durationMs:100000}});
  f.delayed=later();
  f.status="idle";
  const poll=[...timers.entries()].find(([,delay])=>delay===2000);
  assert.ok(poll);
  poll[0]();
  await flush();
  assert.ok(f.stopped);
  assert.equal(desktop.nativePlaybackOwned(),false);
  f.status="playing";
}
async function complete() {
  fixture.delayed.release();
  await flush();
  await flush();
}
afterEach(async()=>{
  fixture.delayed?.release();
  closeDetail();
  await native.closeNative();
  fixture.player?.remove();fixture.detail?.remove();
  timers.clear();
  delete globalThis.__TAURI__;
  Object.assign(globalThis,real);
});

const unindexed = { infoHash: torrent.infoHash, name: torrent.name };
const episodeLink = "#/watch/series/tt9?s=1&e=1&t=94";
for (const action of ["play-best", "play-stream", "play-variant"]) {
  test(action + " refuses a missing episode index without spending the link or touching playback", async () => {
    const f = await setup();
    const source = { ...unindexed };
    f.rows = async () => rows(source);
    await open(episodeLink);
    if (action === "play-stream") await press('[data-action="toggle-sources"]');
    if (action === "play-variant") {
      await press('[data-action="toggle-picker"]');
      await press('[data-action="picker-tier"]');
    }
    const selector = `[data-action="${action}"]`;
    await press(selector);
    assert.deepEqual(f.commands, ["server_base_url"]);
    assert.deepEqual(f.creates, []);
    assert.deepEqual(f.addresses, []);
    assert.match(f.detail.textContent, /choose another source/i);
    assert.match(f.detail.querySelector('[data-action="play-best"]').textContent, /Play from 1:34/);
    source.fileIdx = 0;
    await press(selector);
    assert.deepEqual(f.starts, [94]);
    assert.ok(f.urls[0].endsWith("/0"));
    assert.deepEqual(f.addresses, ["#/watch/series/tt9?s=1&e=1"]);
    assert.doesNotMatch(f.detail.textContent, /choose another source/i);
  });
}

test("desktop verifies the selected file, rejects contradictions and never borrows a sibling or spends a link", async () => {
  const f = await setup(episodeLink);
  for (const change of [
    m => { m.infoHash = "b".repeat(40); },
    m => { m.files.pop(); },
    m => { m.files[1].length = 0; },
    m => { m.files[1].name = "other.mkv"; },
    m => { m.files[1].path = "Season 2/" + m.files[1].name; },
    ...["Title.S01E02.mkv","Title.S01E01E02.mkv","Title.S01E01-02.mkv","Title.S01E01.1x02.mkv",
      "Title.S00E01.mkv","Title.S01E01.sample.mp4","Title.S01E01.srt","Title.S01E01.zip",
      "Title.S01E01\u202emkv.mkv","../Title.S01E01.mkv"].map(name => m => {
        Object.assign(m.files[1], {name, path:"Season 1/"+name});
      }),
  ]) {
    f.manifest = m => { change(m); return new Response(JSON.stringify(m)); };
    await press();
    assert.deepEqual(f.starts, []);
    assert.deepEqual(f.addresses, []);
    assert.equal(f.player.classList.contains("hidden"), true);
    assert.match(f.detail.textContent, /choose another source/i);
    assert.equal(f.detail.querySelector('[data-action="confirm-torrent-file"]'), null);
  }
  f.manifest = null;
  await press();
  assert.deepEqual(f.starts, [94]);
  assert.ok(f.urls[0].endsWith("/1"));
  assert.equal(f.creates.length, 16, "one create per choice, none duplicated at launch");
});

test("an invalid episode request never reaches discovery, and an explicit cancel retires a pending check", async () => {
  const f = await setup(episodeLink);
  for (const file of [{...torrent,fileIdx:-1},{...torrent,infoHash:"discard/this"},{...torrent,url:direct.url}]) {
    assert.equal(await desktop.checkEpisodeFile(file,{id:"show:1:1",season:1,episode:1}, new AbortController().signal),null);
  }
  assert.deepEqual(f.creates,[]);
  const gate = later();
  let signal;
  f.manifest = async (m, abort) => { signal=abort; await gate.promise; return new Response(JSON.stringify(m)); };
  const pending=press();
  await flush();
  await press('[data-action="cancel-torrent-file"]');
  assert.equal(signal.aborted,true);
  gate.release(); await pending;
  assert.deepEqual(f.starts,[]);
  assert.deepEqual(f.addresses,[]);
});

test("an unreadable or oversized desktop manifest is inconclusive and a newer source keeps its player", async () => {
  const f = await setup(episodeLink);
  for (const bad of [
    () => new Response("{}", {status:503}),
    () => new Response("broken"),
    m => new Response(JSON.stringify(m)+" ".repeat(1024*1024)),
    m => Object.defineProperty(new Response(JSON.stringify(m)),"url",{value:"https://media.invalid/"}),
    m => new Response(JSON.stringify(m),{headers:{"Content-Length":"1048577"}}),
  ]) {
    f.manifest = bad;
    await press();
    assert.deepEqual(f.starts, []);
    assert.deepEqual(f.addresses, []);
  }
  const gate = later();
  let signal;
  f.manifest = async (m, abort) => { signal = abort; await gate.promise; return new Response(JSON.stringify(m)); };
  const old = press();
  await flush();
  assert.ok(signal);
  f.rows = async () => rows(direct);
  await open(episodeLink);
  await press();
  gate.release(); await old;
  assert.equal(signal.aborted, true);
  assert.deepEqual(f.starts, []);
  assert.equal(f.web.at(-1).options.startSeconds,94);
  assert.equal(f.commands.includes("mpv_play"), false);
});

test("an unnumbered desktop video needs explicit confirmation of its displayed path, once, by the same viewer", async () => {
  const f = await setup(episodeLink);
  f.manifest = m => {
    Object.assign(m.files[1],{name:"Bonus & Action.mkv",path:"Volume 1/Bonus & Action.mkv"});
    return new Response(JSON.stringify(m));
  };
  const selector='[data-action="confirm-torrent-file"]';
  await press();
  assert.deepEqual(f.starts, []);
  assert.deepEqual(f.addresses, []);
  const old = f.detail.querySelector(selector);
  assert.ok(old);
  assert.match(f.detail.textContent,/Volume 1\/Bonus/);
  assert.match(f.detail.innerHTML,/Bonus &amp; Action/);
  f.profile.nativeBinding = "different";
  await handleDetailClick(old);
  assert.deepEqual(f.starts, []);
  f.profile.nativeBinding = "a";
  await open(episodeLink);
  await press();
  await handleDetailClick(old);
  assert.deepEqual(f.starts, []);
  const confirmed = f.detail.querySelector(selector);
  await press(selector);
  await handleDetailClick(confirmed);
  assert.deepEqual(f.starts,[94]);
  assert.equal(f.creates.length,2);
  assert.ok(f.urls[0].endsWith("/1"));
});

test("a slow file check cannot authorize a changed file index or account", async () => {
  const f = await setup(episodeLink);
  const source = {...torrent};
  f.rows = async () => rows(source);
  await open(episodeLink);
  for (const change of [() => {source.fileIdx = 0;}, () => {f.account++;}, () => {f.profile.nativeBinding="b";}]) {
    f.manifest = m => { change(); return new Response(JSON.stringify(m)); };
    await press();
    assert.deepEqual(f.starts, []);
    assert.deepEqual(f.addresses, []);
  }
});

test("explicit file hints, identity and range contradictions never admit a local episode", async () => {
  const f = await setup(episodeLink);
  const source = {...torrent, behaviorHints:{filename:"Show.S01E02.mkv"}};
  f.rows=async()=>rows(source);
  await open(episodeLink);
  await press();
  assert.deepEqual(f.starts, []);
  delete source.behaviorHints.filename;
  for (const change of [
    m => {m.files[1].fileIdx=0;},
    m => {m.files[1].offset=-1;},
    m => {m.files[1].offset=Number.MAX_SAFE_INTEGER;},
    m => {m.files[1].path=null;},
    m => {m.files[1].name="Title.S01E01junk.mkv";m.files[1].path=m.files[1].name;},
  ]) {
    f.manifest = m => { change(m); return new Response(JSON.stringify(m)); };
    await press();
    assert.deepEqual(f.starts, []);
  }
  f.manifest = m => new Response(JSON.stringify(m),{status:206});
  await press();
  assert.deepEqual(f.starts, []);
  f.manifest = m => {
    const name = "Title.1x01v2.1080p.10bit.mkv";
    Object.assign(m.files[1], {name,path:"Season 1/"+name});
    return new Response(JSON.stringify(m));
  };
  await press();
  assert.deepEqual(f.starts, [94]);
});

test("a listing cannot switch transports during a manifest check or contradict the selected episode", async () => {
  const f = await setup(episodeLink);
  const source = {...torrent};
  f.rows = async () => rows(source);
  await open(episodeLink);
  for (const field of ["url", "ytId", "externalUrl"]) {
    f.manifest = m => { source[field] = direct.url; return new Response(JSON.stringify(m)); };
    await press();
    delete source[field];
    assert.deepEqual(f.web,[]);
    assert.deepEqual(f.starts,[]);
  }
  f.manifest = null;
  source.title = "Title.S04E16.mkv";
  await press();
  assert.deepEqual(f.starts,[]);
  delete source.title;
  for (const change of [
    m => {m.files[0].index = 1;},
    m => {m.files[1].path = "C:/Season 1/" + m.files[1].name;},
    ...[",02", "–02", "+E０２", "~02", "+E٠٢"].map(extra => m => {
      m.files[1].path = m.files[1].name = "Title.S01E01"+extra+".mkv";
    }),
  ]) {
    f.manifest = m => {change(m); return new Response(JSON.stringify(m));};
    await press();
    assert.deepEqual(f.starts,[]);
    assert.equal(f.detail.querySelector('[data-action="confirm-torrent-file"]'), null);
  }
  assert.deepEqual(f.addresses,[]);
});

test("a superseded edition cannot start after waiting for a queued native stop", async () => {
  const f = await setup(episodeLink);
  const source = {...torrent};
  f.rows = async () => rows(source);
  await open(episodeLink);
  f.delayed = later();
  const pending = press();
  await flush();
  assert.equal(f.stopped,true);
  source.fileIdx = 0;
  f.delayed.release();
  await pending;
  assert.deepEqual(f.starts,[]);
});

test("the native overlay rejects ambiguous files without changing current progress or Next", async () => {
  const f = await setup();
  await press();
  const progress = f.progress, next = f.player.onclick;
  const commands = f.commands.slice();
  for (const [stream, options] of [
    [unindexed, {}],
    [unindexed, { item: { type: "movie", id: "film", resumeId: "episode" } }],
    [unindexed, { item: { type: "movie", id: "film" }, onNextEpisode: () => {} }],
    [{ ...unindexed, fileIdx: null }, { item: { type: "movie", id: "film" } }],
    [{ ...torrent, infoHash: true }, {}],
  ]) await native.playNative(stream, "Rejected", options);
  assert.equal(f.progress, progress);
  assert.equal(f.player.onclick, next);
  assert.deepEqual(f.commands, commands);
  assert.equal(f.creates.length, 1);
  progress({ payload: { positionMs: 10000, durationMs: 100000 } });
  assert.deepEqual(f.recorded, ["tt9:1:1"]);
  next({ target: f.player.querySelector('[data-native-action="next"]') });
  await flush();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
});

for (const active of ["native", "web"]) {
  test("a refused Detail selection keeps " + active + " playback and its next action live", async () => {
    const f = await setup();
    const source = { ...(active === "web" ? direct : torrent) };
    f.rows = async () => rows(source);
    await open();
    await press();
    const commands = f.commands.slice(), progress = f.progress, token = f.token, old = f.player.innerHTML;
    delete source.url;
    delete source.fileIdx;
    source.infoHash = torrent.infoHash;
    await press();
    assert.deepEqual(f.commands, commands);
    assert.equal(f.progress, progress);
    assert.equal(f.token, token);
    assert.equal(f.player.innerHTML, old);
    if (active === "web") f.web[0].options.onNextEpisode();
    else {
      progress({ payload: { positionMs: 10000, durationMs: 100000 } });
      assert.deepEqual(f.recorded, ["tt9:1:1"]);
      f.player.onclick({ target: f.player.querySelector('[data-native-action="next"]') });
    }
    await flush();
    assert.equal(f.requests.at(-1), "tt9:1:2");
  });
}

test("an unresolved next listing preserves the episode link for a later explicit file", async () => {
  const f = await setup("#/watch/series/tt9?s=1&e=2&t=99");
  const source = { ...unindexed };
  f.rows = async id => rows(id.endsWith(":1") ? torrent : source);
  await press('[data-action="close-episode"]');
  await press('[data-action="open-episode"][data-video-id="tt9:1:1"]');
  await press();
  await finish();
  await complete();
  assert.deepEqual(f.starts, [75]);
  assert.deepEqual(f.addresses, []);
  assert.match(f.detail.textContent, /choose another source/i);
  f.manifest = m => {
    const file = m.files[1];
    m.files = Array.from({length:8}, (_, i) => ({...file,path:"Part "+i+"/"+file.name,offset:1000*i}));
    return new Response(JSON.stringify(m));
  };
  source.fileIdx = 7;
  await press('[data-action="play-stream"]');
  assert.deepEqual(f.starts, [75, 99]);
  assert.ok(f.urls.at(-1).endsWith("/7"));
});

test("an external listing cannot spend an unresolved native episode's link", async () => {
  const f = await setup("#/watch/series/tt9?s=1&e=2&t=99");
  f.rows = async id => id.endsWith(":1") ? rows(torrent) : [{
    ...rows()[0], streams: [unindexed, { name: "External", externalUrl: "https://example.invalid" }],
  }];
  await press('[data-action="close-episode"]');
  await press('[data-action="open-episode"][data-video-id="tt9:1:1"]');
  await press();
  const progress = f.progress, commands = f.commands.slice();
  f.player.onclick({ target: f.player.querySelector('[data-native-action="next"]') });
  await flush();
  assert.deepEqual(f.addresses, []);
  assert.deepEqual(f.commands, commands);
  assert.equal(f.progress, progress);
  assert.match(f.player.textContent, /back.*choose another source/i);
  assert.match(f.detail.textContent, /Play from 1:39/);
});

for (const ended of [false, true]) {
  test("an unresolved next episode explains the choice over active video or reveals it after end: " + ended, async () => {
    const f = await setup();
    f.rows = async id => rows(id.endsWith(":1") ? direct : unindexed);
    await open();
    await press();
    const video = document.createElement("video");
    video.ended = ended;
    f.player.appendChild(video);
    const token = f.token;
    f.web[0].options.onNextEpisode();
    await flush();
    await flush();
    assert.deepEqual(f.starts, []);
    assert.equal(f.player.classList.contains("hidden"), ended);
    assert.match(f.detail.textContent, /choose another source/i);
    if (!ended) {
      assert.equal(f.token, token);
      assert.equal(f.player.querySelector("video"), video);
      assert.match(f.player.textContent, /back.*choose another source/i);
    }
  });
}

test("only an identified standalone movie may default to zero and a direct URL stays in the webview", async () => {
  const f = await setup();
  f.rows = async () => rows(unindexed);
  for (const [route, type, id] of [["series", "series", "tt9"], ["movie", "series", "tt5"],
    ["series", "movie", "tt9"], ["movie", "movie", "other"]]) {
    f.metadata = { id, type, name: "Unresolved", videos: [] };
    const count = f.requests.length;
    await open("#/detail/" + route + "/" + id);
    if (route === "series") {
      assert.equal(f.requests.length, count, "an empty series never requests movie sources");
      assert.equal(f.detail.querySelector('[data-action="play-best"]'), null);
    } else await press();
    assert.deepEqual(f.starts, []);
  }
  f.metadata = null;
  await open("#/watch/movie/tt5?t=6");
  await press();
  assert.deepEqual(f.starts, [6]);
  assert.ok(f.urls[0].endsWith("/0"));
  f.rows = async () => rows({ ...direct, infoHash: true, fileIdx: null });
  await open(episodeLink);
  await press();
  assert.equal(f.web[0].url, direct.url);
  assert.equal(f.web[0].options.startSeconds, 94);
});

test("the viewer's first desktop play spends even a short film link and later plays resume",async()=>{
  const f=await setup("#/watch/movie/tt5?t=3&play=1");
  assert.deepEqual(f.starts,[]);
  assert.deepEqual(f.addresses,[]);
  await press();
  assert.deepEqual(f.starts,[3]);
  assert.deepEqual(f.addresses,["#/detail/movie/tt5"]);
  assert.doesNotMatch(f.detail.querySelector('[data-action="play-best"]').textContent,/Play from/);
  await native.closeNative();await press();
  assert.deepEqual(f.starts,[3,75]);
});
test("selecting a desktop source row spends the offer for that episode once",async()=>{
  const f=await setup("#/watch/series/tt9?s=1&e=1&t=94");
  await press('[data-action="toggle-sources"]');
  await press('[data-action="play-stream"]');
  assert.deepEqual(f.starts,[94]);
  assert.deepEqual(f.addresses,["#/watch/series/tt9?s=1&e=1"]);
});
test("without a time the ordinary five-second resume threshold remains",async()=>{
  const f=await setup("#/detail/movie/tt5"); f.resume=5;
  await press();assert.deepEqual(f.starts,[null]);assert.deepEqual(f.addresses,[]);
});
test("another episode keeps the offer and natural rollover discards its time",async()=>{
  const f=await setup("#/watch/series/tt9?s=1&e=2&t=99");
  await press('[data-action="close-episode"]');
  await press('[data-action="open-episode"][data-video-id="tt9:1:1"]');
  await press();assert.deepEqual(f.starts,[75]);assert.deepEqual(f.addresses,[]);
  await finish();await complete();
  assert.deepEqual(f.starts, [75], "the shell gave no measured height");
  await press('[data-action="play-stream"]');
  assert.deepEqual(f.starts,[75,75]);
  assert.deepEqual(f.addresses,["#/watch/series/tt9?s=1&e=2"]);
});
test("an awaited native close cannot erase a replacement web overlay",async()=>{
  const f=await setup(); await press(); f.delayed=later();
  const closing=native.closeNative();
  await flush();assert.ok(f.stopped);
  f.token++;f.player.classList.remove("hidden");f.player.innerHTML="<div>New web session</div>";
  await complete();await closing;
  assert.equal(f.player.textContent,"New web session");
  assert.equal(f.player.classList.contains("hidden"),false);
});
test("a web takeover during an awaited finish revokes next even when transport is idle",async()=>{
  const f=await setup();await press();await finish();
  f.token++;f.player.classList.remove("hidden");f.player.innerHTML="<div>Web takeover</div>";
  await complete();
  assert.deepEqual(f.requests,["tt9:1:1"]);
  assert.equal(f.player.textContent,"Web takeover");
});
test("a new native generation retains both its overlay and right to advance",async()=>{
  const f=await setup();await press();await finish();
  const replacement=native.playNative(torrent,"New native session");
  await complete();await replacement;
  assert.deepEqual(f.requests,["tt9:1:1"]);
  assert.match(f.player.textContent,/New native session/);
});
test("a delayed finish cannot treat a reopened detail page as the old owner",async()=>{
  const f=await setup();await press();await finish();
  closeDetail();await open();await complete();
  assert.deepEqual(f.requests,["tt9:1:1","tt9:1:1"]);
  assert.deepEqual(f.starts,[75]);
});
test("account replacement before stop completion cannot launch next",async()=>{
  const f=await setup();await press();await finish();f.account++;
  await complete();assert.deepEqual(f.requests,["tt9:1:1"]);
});
for (const selected of ["tt9:1:3", "tt9:1:1"]) {
  test("a delayed finish respects a fresh episode selection of " + selected, async () => {
    const f = await setup();
    await press();
    await finish();
    await press('[data-action="close-episode"]');
    await press('[data-action="open-episode"][data-video-id="' + selected + '"]');
    await complete();
    assert.deepEqual(f.requests, ["tt9:1:1", selected]);
    assert.deepEqual(f.starts, [75]);
  });
}
test("a delayed finish cannot play behind the viewer's badge chooser", async () => {
  const f = await setup();
  await press();
  await finish();
  globalThis.window = new EventTarget();
  globalThis.HTMLDialogElement = FakeElement;
  document.querySelector = selector => document.body.querySelector(selector);
  FakeElement.prototype.showModal = function () { this.setAttribute("open", ""); };
  FakeElement.prototype.close = function () { this.removeAttribute("open"); };
  try {
    await press('[data-action="toggle-sources"]');
    const chooser = document.getElementById("source-badge-chooser");
    assert.ok(chooser);
    await complete();
    assert.deepEqual(f.requests, ["tt9:1:1"]);
    assert.deepEqual(f.starts, [75]);
    assert.equal(document.getElementById("source-badge-chooser"), chooser);
  } finally {
    closeDetail();
    delete FakeElement.prototype.showModal;
    delete FakeElement.prototype.close;
    delete document.querySelector;
    delete globalThis.HTMLDialogElement;
    delete globalThis.window;
  }
});

test("a later native play revokes an in-flight manual Next lookup",async()=>{
  const f=await setup();await press();
  const lookup=later(); f.rows=()=>lookup.promise;
  f.player.onclick({target:f.player.querySelector('[data-native-action="next"]')});
  await flush();assert.deepEqual(f.requests,["tt9:1:1","tt9:1:2"]);
  await native.playNative(torrent,"Replacement");
  lookup.release(rows());await flush();
  assert.equal(f.starts.length,2);
  assert.match(f.player.textContent,/Replacement/);
});
test("a raw torrent cannot follow a direct source automatically",async()=>{
  const f=await setup(); f.rows=async id=>rows(id.endsWith(":1")?direct:torrent);
  await open();await press();
  assert.equal(f.web.length,1);
  f.web[0].options.onSourceOutcome(direct.url,{kind:"played",width:1920,height:1080});
  f.web[0].options.onNextEpisode();await flush();
  assert.deepEqual(f.starts,[]);
  assert.equal(f.web.length,1);
});

test("the native controller targets only the started, admitted session and its supported actions", async () => {
  const f = await setup();
  assert.equal(native.nativeGamepadTarget(), null);
  await press();
  const handle = native.nativeGamepadTarget();
  assert.equal(typeof handle, "function");
  assert.equal(handle({action:"select"}), true);
  assert.equal(document.activeElement.dataset.nativeAction, "pause");
  assert.equal(handle({action:"moveRight"}), true);
  assert.equal(document.activeElement.dataset.nativeAction, "fwd10");
  assert.equal(handle({action:"playPause"}), true);
  assert.equal(f.commands.at(-1), "mpv_set_paused");
  assert.equal(handle({action:"seekBack", multiplier:3, repeat:true}), true);
  assert.equal(f.seek, -30);
  const commands = f.commands.slice();
  for (const action of ["tracks","previous","sources","info"]) assert.equal(handle({action}), false);
  assert.equal(handle({action:"playPause",repeat:true}), false);
  assert.equal(handle({action:"seekForward",multiplier:Infinity}), false);
  f.profile.nativeBinding = "another";
  assert.equal(handle({action:"playPause"}), false);
  f.profile.nativeBinding = "a";
  f.account++;
  assert.equal(handle({action:"playPause"}), false);
  assert.deepEqual(f.commands, commands);
  await native.closeNative();
  assert.equal(native.nativeGamepadTarget(), null);
  assert.equal(handle({action:"playPause"}), false);
});

test("native controller Next consumes one episode request and a failed start exposes no target", async () => {
  const f = await setup();
  f.failed = true;
  await press();
  assert.equal(native.nativeGamepadTarget(), null);
  f.failed = false;
  await press();
  const handle = native.nativeGamepadTarget();
  assert.equal(handle({action:"next"}), true);
  assert.equal(handle({action:"next"}), false);
  await flush(); await flush();
  assert.deepEqual(f.requests, ["tt9:1:1","tt9:1:2"]);
  assert.deepEqual(f.starts, [75,75], "Next opens source choices without launching an unverified torrent");
});

test("the current manual Next still advances exactly one episode",async()=>{
  const f=await setup();await press();
  f.player.onclick({target:f.player.querySelector('[data-native-action="next"]')});
  await flush();await flush();
  assert.deepEqual(f.requests,["tt9:1:1","tt9:1:2"]);
  assert.deepEqual(f.starts, [75], "no unverified torrent opens automatically");
  await press('[data-action="play-stream"]');
  assert.deepEqual(f.starts,[75,75]);
});

for (const action of ["finish", "close", "replace"]) {
  test("a pending manual Next survives only its own natural stop: " + action, async () => {
    const f = await setup();
    await press();
    const lookup = later();
    f.rows = () => lookup.promise;
    f.player.onclick({ target: f.player.querySelector('[data-native-action="next"]') });
    await flush();
    assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
    await finish();
    await complete();
    if (action === "close") await native.closeNative();
    if (action === "replace") await native.playNative(torrent, "Replacement");
    lookup.release(rows());
    await flush();
    await flush();
    assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"], "only one lookup for episode two");
    if (action === "replace") {
      assert.deepEqual(f.starts, [75, null]);
      assert.match(f.player.textContent, /Replacement/);
    } else {
      assert.deepEqual(f.starts, [75]);
      if (action === "finish") {
        await press('[data-action="play-stream"]');
        assert.deepEqual(f.starts, [75, 75], "the one lookup supplies the viewer's choice");
      } else {
        assert.equal(f.detail.querySelector('[data-action="play-stream"]'), null);
      }
    }
  });
}

test("a pending manual Next is cancelled on a profile rebind",async()=>{
  const f=await setup();await press();
  const lookup=later(); f.rows=()=>lookup.promise;
  f.player.onclick({target:f.player.querySelector('[data-native-action="next"]')});
  await flush();
  f.profile={id:"A",nativeBinding:"new"};
  lookup.release(rows());await flush();
  assert.deepEqual(f.starts,[75]);
  assert.equal(!!f.detail.querySelector('[data-action="play-best"]'),false,"retired rows stay unpublished");
});
test("a profile becoming restricted before completion cancels Next",async()=>{
  const f=await setup();await press();await finish();f.profile={...f.profile,restricted:true};
  await complete();assert.deepEqual(f.requests,["tt9:1:1"]);
});
test("a failed native start cannot claim Next",async()=>{
  const f=await setup(); f.failed=true;await press();
  f.player.onclick?.({target:f.player.querySelector('[data-native-action="next"]')});
  await flush();
  assert.deepEqual(f.requests,["tt9:1:1"]);
});

test("an HTTP play with no first frame cannot roll into a raw torrent", async () => {
  const f = await setup();
  f.rows = async id => rows(id.endsWith(":1") ? direct : torrent);
  await open();
  await press();
  assert.equal(f.web.length, 1);
  f.web[0].options.onNextEpisode();
  await flush();
  assert.deepEqual(f.starts, []);
  assert.ok(f.detail.querySelector('[data-action="play-stream"]'), "the viewer can still pick a row");
});

for (const changed of ["add-on", "release"]) {
  test("native rollover holds a raw torrent after a change of " + changed, async () => {
    const f = await setup();
    await press();
    f.rows = async () => changed === "add-on"
      ? [{ ...rows()[0], transportUrl: "other" }]
      : rows({ ...torrent, behaviorHints: { bingeGroup: "other" } });
    await finish();
    await complete();
    assert.deepEqual(f.starts, [75]);
    assert.ok(f.detail.querySelector('[data-action="play-stream"]'));
    await press('[data-action="play-stream"]');
    assert.deepEqual(f.starts, [75, 75], "an explicit choice can re-anchor the series");
  });
}

for (const [label, bingeGroup] of [["missing", undefined], ["blank", "   "], ["numeric", 7]]) {
  test("a " + label + " release ID cannot authorise automatic torrent continuation", async () => {
    const f = await setup();
    f.rows = async () => rows({ ...torrent, behaviorHints: { bingeGroup } });
    await open();
    await press();
    await finish();
    await complete();
    assert.deepEqual(f.starts, [75]);
    assert.ok(f.detail.querySelector('[data-action="play-stream"]'), "explicit selection remains available");
  });
}

test("retiring Detail cancels a pending next-episode lookup", async () => {
  const f = await setup();
  await press();
  const lookup = later();
  f.rows = () => lookup.promise;
  f.player.onclick({ target: f.player.querySelector('[data-native-action="next"]') });
  await flush();
  closeDetail();
  lookup.release(rows());
  await flush();
  assert.deepEqual(f.starts, [75]);
});

for (const source of [torrent, direct]) {
  test("an existing Kids session omits inactive Next controls for " + (source === torrent ? "native" : "browser") + " playback", async () => {
    const f = await setup();
    f.profile = { ...f.profile, kids: true };
    f.rows = async () => rows(source);
    await open();
    await press();
    if (source === torrent) {
      assert.deepEqual(f.starts, [75], "authorised manual playback is preserved");
      assert.equal(f.player.querySelector('[data-native-action="next"]'), null);
      await finish();
      await complete();
    } else {
      assert.equal(f.web.length, 1);
      assert.equal(f.web[0].options.onNextEpisode, undefined);
      assert.equal(f.web[0].options.onPrepareNextEpisode, undefined);
    }
    assert.equal(f.requests.includes("tt9:1:2"), false);
  });
}

test("a Kids transition cancels a delayed completion", async () => {
  const f = await setup();
  await press();
  await finish();
  f.profile = { ...f.profile, kids: true };
  await complete();
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

test("a delayed pause acknowledgement cannot touch a replacement overlay", async () => {
  const f = await setup();
  await press();
  f.pause = later();
  f.player.onclick({ target: f.player.querySelector('[data-native-action="pause"]') });
  await flush();
  await native.playNative(torrent, "New player");
  const replacement = f.player.querySelector('[data-native-action="pause"]');
  replacement.textContent = "New control";
  f.pause.release();
  await flush();
  assert.equal(replacement.textContent, "New control");
});

for (const input of ["desktop", "TV"]) {
  test(input + " Enter held from Next cannot accept another provider's torrent", async t => {
    const f = await setup();
    if (input === "TV") {
      globalThis.window = Object.assign(new EventTarget(), { webOS: {} });
      globalThis.MutationObserver = class { observe() {} };
      globalThis.requestAnimationFrame = () => 0;
      t.after(() => {
        document.documentElement.classList.remove("tv");
        delete globalThis.window;
        delete globalThis.MutationObserver;
        delete globalThis.requestAnimationFrame;
      });
      f.detail.id = "detail-host";
      f.detail.classList.add("active");
      const { initTvPlatform } = await import("./tvnav.ts");
      initTvPlatform();
      assert.ok(document.documentElement.classList.contains("tv"));
    }
    f.player.addEventListener("click", event => f.player.onclick?.(event));
    f.detail.addEventListener("click", event => void handleDetailClick(event.target));
    // Model the button's default Enter activation only when the keydown wasn't consumed.
    const enter = async repeat => {
      const button = document.activeElement;
      assert.equal(button.tagName, "BUTTON");
      if (button.dispatchEvent(keydown("Enter", { repeat }))) button.click();
      await flush();
      await flush();
    };
    await press();
    f.rows = async () => [{ ...rows()[0], transportUrl: "other" }];
    f.player.querySelector('[data-native-action="next"]').focus();
    await enter(false);
    assert.equal(document.activeElement.dataset.action, "play-stream");
    assert.equal(document.activeElement.dataset.base, "other");
    assert.deepEqual(f.starts, [75]);
    await enter(true);
    assert.deepEqual(f.starts, [75], "holding Next must not accept a different provider");
    await enter(false);
    assert.deepEqual(f.starts, [75, 75], "a fresh press can choose that source");
  });
}
