import { Storage } from "./auth-adoption.fixtures.mjs";
import test, { afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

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
  "../lib/streamBackups": `import {streamLookup as real} from "${new URL("./streamBackups.ts",import.meta.url).href}";
    export const streamLookup=(...args)=>{const lookup=real(...args); if(f.backup)lookup.more=f.backup;return lookup;};`,
  "../lib/store": `export const installedUrls=()=>f.providers.map(addon=>addon.transportUrl);
    export const captureProgressAdmission=()=>{const a=f.account;return ()=>a===f.account};
    export const cwPosition=()=>f.resume; export const completedMovieIds=()=>null; export const completedEpisodeIds=()=>new Set(); export const cwProgressForEpisodes=ids=>ids.map(()=>0);export const cwResumeId=()=>null;
    export const inLibrary=()=>false;export const toggleLibrary=()=>{};export const hasNativeAccountProjection=()=>false;
    export const canEditAccountWatchlist=()=>false;export const inAccountWatchlist=()=>false;export const setAccountWatchlist=()=>false;`,
  "../lib/settings": `export const getSettings=()=>({useAddonOrder:true,onlineSkipSuggestions:f.skipAllowed===true,hideWords:"",requireWords:"",safetyFilter:"off",audioLang:"en",preferredQuality:0,...f.episodeSettings});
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
  "./store": `export const captureProgressAdmission=item=>{const a=f.account;return Object.assign(()=>a===f.account,
      {movieEnd:item?.type==="movie"?()=>f.movieEnds++:undefined})};
    export const recordProgress=(item,t,d,admitted)=>{if(admitted())f.recorded.push(item.resumeId)};
    export const cwPosition=()=>f.resume;`,
  "./settings": `export const getSettings=()=>({timeLabelMode:"total",showClock:false,...f.trackSettings});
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
FakeElement.prototype.append = function (...nodes) {
  for (const node of nodes) this.appendChild(node);
};
globalThis.document=document;
FakeElement.prototype.replaceChildren = function (...nodes) {
  this.textContent = "";
  this.append(...nodes);
};
const viewerWindow = Object.assign(new EventTarget(), { setTimeout, clearTimeout });
globalThis.window = viewerWindow;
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
  await openDetail(fixture.detail,fixture.providers,series?"series":"movie",series?"tt9":"tt5");
  await flush();
}
async function setup(hash, legacy = false) {
  const f=fixture;
  Object.assign(f,{player:element(),detail:element(),profile:{id:"A",nativeBinding:"a"},account:1,token:0,
    metadata:null,providers:[],backup:null,episodeSettings:null,movieEnds:0,creates:[],commands:[],urls:[],starts:[],addresses:[],requests:[],web:[],recorded:[],resume:75,rows:async()=>rows(),
    progress:null,status:"playing",readStatus:null,delayed:null,failed:false,stopped:false,pause:null,manifest:null});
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
    const name = f.requests.at(-1) === "tt5" ? "Film.mkv" : "Title.S01E" + String(number).padStart(2,"0") + ".mkv";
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
    if(command==="server_base_url")return legacy ? "http://127.0.0.1:49152" :
      {base:"http://127.0.0.1:49152",contract:1,methods:["mpv_play","mpv_stop","mpv_seek_relative","mpv_set_paused","mpv_status"]};
    if(command==="mpv_play"){f.starts.push(args.start);if(f.failed)throw new Error("fixture");return legacy ? undefined : String(f.starts.length);}
    if(command==="mpv_status")return f.readStatus ? f.readStatus(args) : {state:f.status};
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
async function pollStatus() {
  const poll=[...timers.entries()].find(([,delay])=>delay===2000);
  assert.ok(poll);
  poll[0]();
  await flush();
}
function eof(sessionId = String(fixture.starts.length)) {
  return { state: "idle", reason: "eof", sessionId };
}
async function finish() {
  const f=fixture;
  f.progress({payload:{sessionId:String(f.starts.length),positionMs:98000,durationMs:100000}});
  f.delayed=later();
  f.readStatus = () => eof();
  await pollStatus();
  assert.ok(f.stopped);
  assert.equal(desktop.nativePlaybackOwned(),false);
  f.readStatus = null;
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

async function nativeReplayFixture(supported = ["mpv_set_replay_range", "mpv_step_frame"]) {
  const f = await setup("#/watch/movie/tt5");
  const invoke = globalThis.__TAURI__.core.invoke;
  const actions = [];
  const state = { sample: { positionMs: 20123, durationMs: 1800000, paused: false } };
  globalThis.__TAURI__.core.invoke = async (name, args) => {
    const reply = await invoke(name, args);
    if (name === "server_base_url") reply.methods.push("mpv_replay_position", ...supported);
    if (name === "mpv_replay_position") return state.sample;
    if (supported.includes(name)) {
      actions.push([name, args]);
      if (state.failed) throw Error("unavailable");
      if (name === "mpv_set_replay_range") state.armed = args.startMs !== null;
      if (state.pending) await state.pending;
    }
    return reply;
  };
  assert.ok(await desktop.primeTorrentServer());
  await press();
  const button = action => f.player.querySelector('[data-replay="' + action + '"]');
  const shown = action => !!button(action) && !button(action).closest("[hidden]");
  const open = async () => {
    if (f.player.querySelector(".pa-native").hidden) f.player.querySelector("[data-player-more]").click();
    await flush();
    if (shown("tools") && button("tools").getAttribute("aria-expanded") === "false") button("tools").click();
  };
  const pick = async action => {
    await open();
    assert.ok(shown(action), "native replay action " + action);
    button(action).focus();
    button(action).click();
    await flush();
  };
  return { f, state, actions, button, open, shown, pick };
}

test("native marks take fresh session-bound samples and Clear crosses the same narrow bridge", async () => {
  const ui = await nativeReplayFixture();
  const { state, f, actions } = ui;
  await ui.pick("a");
  assert.match(ui.button("tools").textContent, /A 0:20/);
  state.sample.positionMs = 21500;
  await ui.pick("b");
  assert.deepEqual(actions, []);
  state.sample.positionMs = 36789;
  await ui.pick("b");
  assert.deepEqual(actions, [["mpv_set_replay_range", { sessionId: "1", startMs: 20123, endMs: 36789 }]]);
  assert.match(ui.button("tools").textContent, /A 0:20.*B 0:36/);
  assert.ok(!ui.shown("frame") && !ui.shown("captions") && !ui.shown("mute"));
  await ui.pick("clear");
  assert.deepEqual(actions.at(-1), ["mpv_set_replay_range", { sessionId: "1", startMs: null, endMs: null }]);
  assert.equal(ui.shown("clear"), false);
  await ui.pick("a");
  state.sample.positionMs = 101000;
  await ui.pick("b");
  f.progress({ payload: { sessionId: "1", positionMs: 1720000, durationMs: 1800000 } });
  await flush();
  assert.deepEqual(actions.at(-1), ["mpv_set_replay_range", { sessionId: "1", startMs: null, endMs: null }]);
  assert.ok(!ui.shown("clear"));
});

function leaveAndReturn() {
  for (const id of ["other", "owner"]) {
    window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.web.activeProfile.v1", newValue: id }));
  }
}

test("leaving and returning between polls clears the shell repeat immediately", async () => {
  const ui = await nativeReplayFixture();
  await ui.pick("a");
  ui.state.sample.positionMs = 35500;
  await ui.pick("b");
  assert.equal(ui.state.armed, true);
  window.dispatchEvent(Object.assign(new Event("storage"), { key: "unrelated" }));
  assert.equal(ui.state.armed, true);
  leaveAndReturn();
  await flush();
  assert.equal(ui.state.armed, false);
  assert.equal(ui.actions.length, 2);
  assert.deepEqual(ui.actions[1], ["mpv_set_replay_range", { sessionId: "1", startMs: null, endMs: null }]);
  assert.ok(!ui.shown("tools"));
});

test("a pending frame sample loses permission even if the same viewer returns before the reply", async () => {
  const ui = await nativeReplayFixture();
  ui.state.sample.paused = true;
  await ui.open();
  assert.ok(ui.shown("frame"));
  const waiting = later();
  ui.state.sample = waiting.promise;
  ui.button("frame").click();
  await flush();
  assert.equal(ui.f.commands.at(-1), "mpv_replay_position");
  leaveAndReturn();
  waiting.release({ positionMs: 24500, durationMs: 1800000, paused: true });
  await flush();
  assert.deepEqual(ui.actions, []);
  assert.ok(!ui.shown("frame"));
});

test("native frame step needs both a reported pause and capability, including at activation", async () => {
  const ui = await nativeReplayFixture(["mpv_step_frame"]);
  ui.state.sample.paused = true;
  await ui.open();
  assert.ok(!ui.shown("a"));
  assert.ok(ui.shown("frame"));
  ui.state.sample.paused = false;
  ui.button("frame").click();
  await flush();
  assert.deepEqual(ui.actions, []);
  native.dismissNativeBrowser();
  ui.state.sample.paused = true;
  await ui.pick("frame");
  assert.deepEqual(ui.actions, [["mpv_step_frame", { sessionId: "1" }]]);
  assert.equal(ui.f.commands.includes("mpv_seek_relative"), false);
});

test("late marks cannot mutate a replacement session or an account that lost ownership", async () => {
  const ui = await nativeReplayFixture(["mpv_set_replay_range"]);
  await ui.pick("a");
  const waiting = later();
  ui.state.sample = waiting.promise;
  ui.button("b").click();
  ui.button("b").click();
  await flush();
  ui.f.account++;
  waiting.release({ positionMs: 50000, durationMs: 1800000, paused: true });
  await flush();
  assert.deepEqual(ui.actions, []);
  await pollStatus();
  ui.button("a")?.click();
  await flush();
  assert.deepEqual(ui.actions, []);
});

test("unadvertised native replay, including a legacy shell, stays out of the menu", async () => {
  const f = await setup();
  await press();
  f.player.querySelector("[data-player-more]").click();
  await flush();
  assert.ok(!f.player.querySelector('[data-replay="tools"]'));
  assert.ok(!f.commands.includes("mpv_replay_position"));
});

test("an in-range native seek retains repeat and an outside seek follows the shell's actual range", async () => {
  const ui = await nativeReplayFixture();
  await ui.pick("a");
  ui.state.sample.positionMs = 53123;
  await ui.pick("b");
  Object.assign(ui.state.sample, { startMs: 20123, endMs: 53123, positionMs: 30123 });
  const seek = () => ui.f.player.onclick({ target: ui.f.player.querySelector('[data-native-action="fwd10"]') });
  seek();
  await flush();
  assert.equal(ui.actions.length, 1, "no redundant unconditional clear on a relative seek");
  assert.match(ui.button("tools").textContent, /A 0:20.*B 0:53/);
  ui.state.sample = { positionMs: 57000, durationMs: 1800000, paused: false };
  seek();
  await flush();
  assert.doesNotMatch(ui.button("tools").textContent, /B 0:53/);
});

test("a delayed native range cannot rearm after Clear or a transfer to another file", async () => {
  const ui = await nativeReplayFixture();
  await ui.pick("a");
  ui.state.sample.positionMs = 44000;
  const waiting = later();
  ui.state.pending = waiting.promise;
  await ui.pick("b");
  assert.equal(ui.actions.length, 1);
  ui.button("clear").click();
  native.dismissNativeBrowser();
  await ui.open();
  assert.ok(!ui.shown("a"), "a late cleanup cannot collide with a newer set on the same file");
  assert.equal(ui.state.armed, false, "Clear must reach the shell before the install replies");
  assert.equal(ui.actions.length, 2);
  waiting.release();
  await flush();
  assert.ok(!ui.shown("clear"));
  assert.equal(ui.actions.length, 3, "late installation success still requires a compensating Clear");
  assert.deepEqual(ui.actions.at(-1), ["mpv_set_replay_range", { sessionId: "1", startMs: null, endMs: null }]);
});

test("a rejected range has visible feedback, and a live native item gets no replay contract", async () => {
  const ui = await nativeReplayFixture();
  await ui.pick("a");
  ui.state.sample.positionMs = 30000;
  ui.state.failed = true;
  await ui.pick("b");
  assert.doesNotMatch(ui.button("tools").textContent, /B 0:30/);
  assert.match(ui.f.player.querySelector("[data-replay-status]").textContent, /Could not repeat/);
  await native.playNative(torrent, "Scheduled", { live: true, item: { id: "s", type: "movie", name: "Scheduled" } });
  await ui.open();
  assert.ok(!ui.button("tools"));
});

test("a lost native range reply must not suppress status monitoring or restore a cancelled range", async t => {
  const ui = await nativeReplayFixture();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  await ui.pick("a");
  ui.state.sample.positionMs = 44000;
  const waiting = later();
  ui.state.pending = waiting.promise;
  await ui.pick("b");
  t.mock.timers.tick(8000);
  await flush();
  assert.equal(ui.state.armed, false, "do not await a potentially lost reply to clear the native loop");
  assert.equal(ui.actions.length, 2);
  const before = ui.f.commands.filter(key => key === "mpv_status").length;
  await pollStatus();
  assert.equal(ui.f.commands.filter(key => key === "mpv_status").length, before + 1);
  waiting.release();
  await flush();
  assert.equal(ui.actions.length, 3, "also clear a late native success");
  assert.deepEqual(ui.actions.at(-1), ["mpv_set_replay_range", { sessionId: "1", startMs: null, endMs: null }]);
  assert.ok(!ui.shown("clear"));
});

test("a permanently lost B reply cannot strand native playback or disable later marks", async t => {
  const ui = await nativeReplayFixture();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  await ui.pick("a");
  ui.state.sample.positionMs = 44000;
  ui.state.pending = new Promise(() => {});
  await ui.pick("b");
  ui.state.pending = null;
  assert.equal(ui.state.armed, true);
  t.mock.timers.tick(5100);
  await flush();
  assert.deepEqual(ui.actions[1], ["mpv_set_replay_range", { sessionId: "1", startMs: null, endMs: null }]);
  assert.equal(ui.state.armed, false);
  native.dismissNativeBrowser();
  await ui.pick("a");
  assert.match(ui.button("tools").textContent, /A 0:44/);
});

test("a failed timeout cleanup keeps the shell's confirmed repeat available for an explicit Clear", async t => {
  const ui = await nativeReplayFixture();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  await ui.pick("a");
  ui.state.sample.positionMs = 44000;
  ui.state.pending = new Promise(() => {});
  await ui.pick("b");
  ui.state.pending = null;
  ui.state.failed = true;
  Object.assign(ui.state.sample, { positionMs: 30000, startMs: 20123, endMs: 44000 });
  t.mock.timers.tick(5100);
  await flush();
  assert.equal(ui.state.armed, true);
  assert.ok(ui.shown("clear"));
  assert.match(ui.button("tools").textContent, /A 0:20.*B 0:44/);
  ui.state.failed = false;
  await ui.pick("clear");
  assert.equal(ui.state.armed, false);
  assert.ok(!ui.shown("clear"));
});

test("a late reply for a timed-out range cannot erase a newer repeat in the same native file", async t => {
  const ui = await nativeReplayFixture();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const waiting = later();
  await ui.pick("a");
  ui.state.sample.positionMs = 44000;
  ui.state.pending = waiting.promise;
  await ui.pick("b");
  ui.state.pending = null;
  t.mock.timers.tick(5100);
  await flush();
  native.dismissNativeBrowser();
  await ui.pick("a");
  ui.state.sample.positionMs = 52000;
  await ui.pick("b");
  waiting.release();
  await flush();
  assert.equal(ui.state.armed, true);
  assert.deepEqual(ui.actions.at(-1), ["mpv_set_replay_range", { sessionId: "1", startMs: 44000, endMs: 52000 }]);
});

const unindexed = { infoHash: torrent.infoHash, name: torrent.name };
const episodeLink = "#/watch/series/tt9?s=1&e=1&t=94";

test("a pending listener cannot hold the status monitor or survive its own idle transition", async () => {
  const f = await setup();
  const registration = later();
  let off = 0, done = false, report;
  globalThis.__TAURI__.event.listen = async (_, callback) => {
    report = callback;
    await registration.promise;
    return () => { off++; };
  };
  const opening = press().then(() => { done = true; });
  try {
    await flush();
    await flush();
    assert.ok(report);
    assert.ok(done, "starting a file must not await the event subscription");
    f.readStatus = () => eof();
    await pollStatus();
    assert.equal(desktop.nativePlaybackOwned(), false);
    assert.equal(f.player.classList.contains("hidden"), true);
  } finally {
    registration.release();
    await opening;
    await flush();
  }
  assert.equal(off, 1);
  report({ payload: { sessionId: "1", positionMs: 99000, durationMs: 100000 } });
  assert.deepEqual(f.recorded, []);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

test("a hung status call stays single flight and its late idle cannot finish a playing episode", async () => {
  const f = await setup();
  await press();
  const delayed = later();
  const notice = f.player.querySelector("[data-native-status]");
  f.progress({ payload: { sessionId: "1", positionMs: 97000, durationMs: 100000 } });
  f.readStatus = () => delayed.promise;
  await pollStatus();
  await pollStatus();
  await pollStatus();
  assert.equal(f.commands.filter(command => command === "mpv_status").length, 1);
  assert.match(notice.textContent, /status/i);
  assert.equal(f.player.classList.contains("hidden"), false);
  delayed.release(eof());
  await flush();
  assert.ok(desktop.nativePlaybackActive());
  f.readStatus = null;
  await pollStatus();
  assert.equal(notice.textContent, "");
  assert.deepEqual(f.recorded, []);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

test("repeated rejected or malformed status replies show a recoverable warning without claiming completion", async () => {
  const f = await setup();
  await press();
  const notice = f.player.querySelector("[data-native-status]");
  f.progress({ payload: { sessionId: "1", positionMs: 97000, durationMs: 100000 } });
  f.readStatus = async () => { throw new Error("fixture"); };
  await pollStatus();
  assert.equal(notice.textContent, "");
  await pollStatus();
  assert.match(notice.textContent, /status/i);
  f.readStatus = () => ({ state: "unknown" });
  await pollStatus();
  assert.match(notice.textContent, /status/i);
  assert.deepEqual(f.recorded, []);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
  f.player.onclick({ target: f.player.querySelector('[data-native-action="pause"]') });
  assert.equal(f.commands.at(-1), "mpv_set_paused");
  f.readStatus = null;
  await pollStatus();
  assert.equal(notice.textContent, "");
  f.status = "failed";
  await pollStatus();
  assert.match(notice.textContent, /stopped unexpectedly/);
  assert.deepEqual(f.recorded, []);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

for (const playback of ["end only", "resumed tail", "rewind", "jump", "seek", "played"]) {
  test("desktop movie count requires forward playback and confirmed EOF · " + playback, async t => {
    const f = await setup("#/watch/movie/tt5");
    let clock = 100;
    t.mock.method(performance, "now", () => clock);
    await press();
    const report = seconds => f.progress({ payload: { sessionId: "1", positionMs: seconds * 1000, durationMs: 100000 } });
    if (playback !== "end only") {
      const run = (start, end) => {
        for (let i = start; i <= end; i += 5) { report(i); clock += 5000; }
      };
      if (playback === "resumed tail") run(88, 93);
      else if (playback === "rewind") { run(48, 93); run(48, 93); }
      else if (playback === "jump") { run(3, 8); run(88, 93); }
      else run(3, 93);
      if (playback === "seek") {
        f.player.onclick({ target: f.player.querySelector('[data-native-action="fwd10"]') });
        await flush();
      }
    }
    clock += 5000;
    report(98);
    assert.equal(f.movieEnds, 0, "progress alone is never a play");
    f.readStatus = () => eof();
    await pollStatus();
    assert.equal(f.movieEnds, Number(playback === "played"));
  });
}

test("the shell must confirm this file before a near-end report can finish it", async () => {
  const f = await setup();
  await press();
  f.progress({ payload: { sessionId: "1", positionMs: 96000, durationMs: 100000 } });
  assert.deepEqual(f.recorded, []);
  for (const invalid of [eof("2"), eof(1), { state: "idle", reason: "eof" }]) {
    f.readStatus = () => invalid;
    await pollStatus();
    assert.ok(desktop.nativePlaybackActive(), "an unverified end cannot close this file");
    assert.deepEqual(f.recorded, []);
    assert.deepEqual(f.requests, ["tt9:1:1"]);
  }
  // Invalid status retires the old near-end evidence. A fresh report can confirm this file again.
  f.progress({ payload: { sessionId: "1", positionMs: 99500, durationMs: 100000 } });
  f.readStatus = () => eof();
  await pollStatus();
  assert.deepEqual(f.recorded, ["tt9:1:1"]);
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
});

test("native Next refreshes an empty listing once and still requires a viewer pick", async () => {
  const f = await setup();
  await press();
  let reads = 0;
  f.rows = async id => id === "tt9:1:2" && ++reads === 1 ? [] : rows(direct);
  f.progress({ payload: { sessionId: "1", positionMs: 99500, durationMs: 100000 } });
  f.readStatus = () => eof();
  await pollStatus();
  await flush();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2", "tt9:1:2"]);
  assert.equal(f.web.length, 0);
  assert.equal(f.creates.length, 1);
  await press();
  assert.equal(f.web.length, 1);
});

for (const mode of ["crosses end", "new sample", "reversed", "failed seek", "stopped", "other session", "expired"]) {
  test("desktop forward step across EOF before the next progress sample (" + mode + ")", async t => {
    const f = await setup();
    await press();
    let now = performance.now();
    t.mock.method(performance, "now", () => now);
    const progress = positionMs => f.progress({ payload: { sessionId: "1", positionMs, durationMs: 185000 } });
    const skip = action => f.player.onclick({ target: f.player.querySelector('[data-native-action="' + action + '"]') });
    progress(175000); // 94.6%. A ten-second step lands at the end, before the next five-second mpv report.
    if (mode === "failed seek") {
      const invoke = globalThis.__TAURI__.core.invoke;
      globalThis.__TAURI__.core.invoke = async (command, args) => {
        if (command === "mpv_seek_relative") throw new Error("fixture");
        return invoke(command, args);
      };
    }
    skip("fwd10");
    await flush();
    if (mode === "reversed") { skip("back10"); await flush(); }
    if (mode === "new sample") progress(155000);
    if (mode === "expired") now += 61000;
    const written = [...f.recorded];
    f.readStatus = () => mode === "stopped" ? { ...eof(), reason: "stopped" } : eof(mode === "other session" ? "2" : "1");
    await pollStatus();
    await flush();
    assert.deepEqual(f.requests, mode === "crosses end" ? ["tt9:1:1", "tt9:1:2"] : ["tt9:1:1"]);
    assert.deepEqual(f.recorded, written, "a jump alone never credits completion");
  });
}

for (const [mode, advances] of [
  ["three quick steps", true], ["two settled steps", true], ["plays the last three seconds", true],
  ["step back and forward", true], ["reversed during burst", false], ["failed middle step", false],
  ["premature end", false], ["lost status", false], ["paused time", false], ["resumed through end", true],
]) {
  test("desktop episode EOF between progress samples, " + mode, async t => {
    const f = await setup();
    await press();
    let now = performance.now();
    t.mock.method(performance, "now", () => now);
    const skip = (action = "fwd10") => f.player.onclick({ target: f.player.querySelector('[data-native-action="' + action + '"]') });
    const sample = seconds => f.progress({ payload: { sessionId: "1", positionMs: seconds * 1000, durationMs: 185000 } });
    if (mode === "failed middle step") {
      const invoke = globalThis.__TAURI__.core.invoke;
      let step = 0;
      globalThis.__TAURI__.core.invoke = async (command, args) => {
        if (command === "mpv_seek_relative" && ++step === 2) throw new Error("fixture");
        return invoke(command, args);
      };
    }
    switch (mode) {
      case "three quick steps":
      case "failed middle step":
        sample(160); skip(); skip(); skip();
        break;
      case "two settled steps":
        sample(170); skip(); await flush(); now += 400; skip();
        break;
      case "plays the last three seconds":
        sample(172); skip(); await flush(); now += 3000;
        break;
      case "step back and forward":
        sample(175); skip("back10"); await flush(); skip(); skip();
        break;
      case "reversed during burst":
        sample(170); skip(); skip(); skip("back10");
        break;
      case "premature end":
        sample(140); skip(); await flush(); now += 10000;
        break;
      case "lost status":
        sample(175); skip(); await flush();
        f.readStatus = () => { throw new Error("fixture"); };
        await pollStatus();
        break;
      case "paused time":
      case "resumed through end":
        sample(172); skip(); await flush(); skip("pause"); await flush();
        now += mode === "paused time" ? 3000 : 20000;
        skip("pause"); await flush();
        if (mode === "resumed through end") now += 3000;
        break;
    }
    await flush();
    const written = [...f.recorded];
    f.readStatus = () => eof("1");
    await pollStatus();
    await flush();
    assert.deepEqual(f.requests, advances ? ["tt9:1:1", "tt9:1:2"] : ["tt9:1:1"]);
    assert.deepEqual(f.recorded, written);
  });
}

for (const [position, elapsed, advances] of [
  [178, 3000, true], [178, 6000, true], [178, 12000, true], [172, 9000, true],
  [175, 60000, true], [175, 60001, false], [165, 30000, true], [164, 16000, false], [165, 3000, false],
]) {
  test(`desktop jump from ${position}s then EOF after ${elapsed}ms without another position`, async t => {
    const f = await setup();
    await press();
    // A fractional clock origin used to put the 30th poll a few ulps past 60s.
    let now = 2000.001;
    t.mock.method(performance, "now", () => now);
    f.progress({ payload: { sessionId: "1", positionMs: position * 1000, durationMs: 185000 } });
    f.player.onclick({ target: f.player.querySelector('[data-native-action="fwd10"]') });
    await flush();
    const written = [...f.recorded];
    // The status channel stays responsive even when mpv is still seeking.
    for (let ms = 2000; ms < elapsed; ms += 2000) {
      now += 2000;
      await pollStatus();
      await flush();
    }
    now += elapsed % 2000 || 2000;
    f.readStatus = () => eof("1");
    await pollStatus();
    await flush();
    assert.deepEqual(f.requests, advances ? ["tt9:1:1", "tt9:1:2"] : ["tt9:1:1"]);
    assert.deepEqual(f.recorded, written, "a loaded jump never earns a watched mark");
  });
}

test("a pre-seek end response cannot close the new playback position", async () => {
  const f = await setup();
  await press();
  const delayed = later();
  f.progress({ payload: { sessionId: "1", positionMs: 98000, durationMs: 100000 } });
  f.readStatus = () => delayed.promise;
  await pollStatus();
  f.player.onclick({ target: f.player.querySelector('[data-native-action="back10"]') });
  await flush();
  assert.ok(f.commands.includes("mpv_seek_relative"));
  f.progress({ payload: { sessionId: "1", positionMs: 99000, durationMs: 100000 } });
  delayed.release(eof());
  await flush();
  assert.ok(desktop.nativePlaybackActive());
  assert.deepEqual(f.recorded, []);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
  f.readStatus = () => eof();
  await pollStatus();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
});

for (const reason of ["stopped", "not started", "unknown", undefined]) {
  test("explicit shell idle " + reason + " cannot convert near-end progress to a completed episode", async () => {
    const f = await setup();
    await press();
    f.progress({ payload: { sessionId: "1", positionMs: 99000, durationMs: 100000 } });
    f.readStatus = () => ({ state: "idle", reason });
    await pollStatus();
    assert.deepEqual(f.recorded, []);
    assert.deepEqual(f.requests, ["tt9:1:1"]);
    assert.equal(f.player.classList.contains("hidden"), true);
  });
}

test("a denied event API leaves status and Back operational", async () => {
  const f = await setup();
  Object.defineProperty(globalThis.__TAURI__, "event", { get() { throw new Error("denied"); } });
  await press();
  await pollStatus();
  assert.equal(f.commands.at(-1), "mpv_status");
  f.player.onclick({ target: f.player.querySelector('[data-native-action="close"]') });
  await flush();
  assert.equal(desktop.nativePlaybackOwned(), false);
  assert.equal(f.player.classList.contains("hidden"), true);
});

test("a corrected position replaces near-end evidence before the stop", async () => {
  const f = await setup();
  await press();
  f.progress({ payload: { sessionId: "1", positionMs: 99000, durationMs: 100000 } });
  f.progress({ payload: { sessionId: "1", positionMs: 31000, durationMs: 100000 } });
  f.readStatus = () => eof();
  await pollStatus();
  assert.deepEqual(f.recorded, ["tt9:1:1"]);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

test("an old position is insufficient when shell progress stalls but a fresh end arrives", async t => {
  const f = await setup();
  await press();
  let now = 500;
  t.mock.method(performance, "now", () => now);
  f.progress({ payload: { sessionId: "1", positionMs: 99000, durationMs: 100000 } });
  now += 30000;
  f.readStatus = () => eof();
  await pollStatus();
  assert.deepEqual(f.recorded, []);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
  assert.equal(f.player.classList.contains("hidden"), true);
});

test("a native source switch at zero ignores the old resume position even during a seek", async () => {
  const f = await setup("#/detail/movie/tt5");
  const item = { id: "tt5", type: "movie", name: "Film" };
  let replacement;
  const browse = {
    item, current: () => true,
    sources: () => [{
      stream: direct, addon: "Second", current: false,
      facts: () => ({ quality: "1080p", pills: [], facts: [] }),
      select: startSeconds => {
        replacement = native.playNative({ ...torrent, fileIdx: 0 }, "Second", { item, startSeconds });
        return true;
      },
    }],
  };
  f.resume = 0;
  await native.playNative(torrent, "Film", { item, canControl: () => true, browse });
  f.progress({ payload: { sessionId: "1", positionMs: 90500, durationMs: 100000 } });
  f.resume = 90.5;
  const handle = native.nativeGamepadTarget();
  assert.equal(handle({ action: "seekBack", multiplier: 1 }), true);
  assert.equal(handle({ action: "sources" }), true);
  f.player.querySelector(".pb-source").onclick();
  await replacement;
  assert.deepEqual(f.starts, [null, null], "the mpv bridge receives no saved seek for the new file");
});

for (const kind of ["current", "legacy", "seek"]) {
  test("native Sources transfers only a bound playhead, " + kind, async () => {
    const f = await setup(undefined, kind === "legacy");
    let transferred;
    const browse = {
      item: { id: "tt0001234", name: "Film", type: "movie" }, current: () => true,
      sources: () => [{
        stream: direct, addon: "Second", current: false,
        facts: () => ({ quality: "1080p", pills: [], facts: [] }),
        select: position => { transferred = position; return true; },
      }],
    };
    await native.playNative(torrent, "Film", { startSeconds: 21, canControl: () => true, browse });
    f.progress({ payload: { sessionId: kind === "legacy" ? undefined : "1", positionMs: 90500, durationMs: 100000 } });
    const handle = native.nativeGamepadTarget();
    if (kind === "seek") assert.equal(handle({ action: "seekBack", multiplier: 1 }), true);
    assert.equal(handle({ action: "sources" }), true);
    f.player.querySelector(".pb-source").onclick();
    assert.equal(transferred, kind === "current" ? 90.5 : 21);
  });
}

test("legacy controls and time remain available without inferring completion from unbound progress", async () => {
  const f = await setup(undefined, true);
  await press();
  f.progress({ payload: { positionMs: 99000, durationMs: 100000 } });
  assert.equal(f.player.querySelector("[data-native-position]").textContent, "1:39");
  f.player.onclick({ target: f.player.querySelector('[data-native-action="pause"]') });
  assert.equal(f.commands.at(-1), "mpv_set_paused");
  f.status = "idle";
  await pollStatus();
  assert.deepEqual(f.recorded, []);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
  assert.equal(f.player.classList.contains("hidden"), true);
});

for (const retired of ["account", "profile", "overlay", "hidden", "other file"]) {
  test("an outstanding idle and progress cannot change a replacement " + retired, async () => {
    const f = await setup();
    await press();
    const report = f.progress, delayed = later();
    f.readStatus = () => delayed.promise;
    await pollStatus();
    if (retired === "account") f.account++;
    if (retired === "profile") f.profile = { ...f.profile, nativeBinding: "changed" };
    if (retired === "overlay") f.player.innerHTML = "<b>Replacement content</b>";
    if (retired === "hidden") f.player.classList.add("hidden");
    if (retired === "other file") await native.playNative(torrent, "Other file");
    const before = f.player.innerHTML;
    report({ payload: { sessionId: "1", positionMs: 97000, durationMs: 100000 } });
    delayed.release(eof("1"));
    await flush();
    assert.deepEqual(f.recorded, []);
    assert.equal(f.player.innerHTML, before);
    assert.ok(desktop.nativePlaybackActive());
    assert.deepEqual(f.requests, ["tt9:1:1"]);
  });
}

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

for (const action of ["retry-provider", "all-backups"]) {
  test(`a late ${action} cannot invalidate a healthy episode file confirmation`, async () => {
    const f = await setup(episodeLink);
    const held = later(), fault = {addonName:"B", transportUrl:"b", streams:[], issue:"HTTP 503"};
    f.providers = ["a","b"].map(transportUrl => ({transportUrl, manifest:{name:transportUrl}}));
    f.rows = async () => [...rows(), fault];
    let pending = false;
    const load = async () => { pending = true; await held.promise; return [...rows(), fault]; };
    if (action === "all-backups") f.backup = {current:()=>true, sufficient:()=>true, load};
    await open(episodeLink);
    f.rows = async () => (await load()).slice(1);
    const retry = press(`[data-action="${action}"]`);
    await flush();
    assert.equal(pending, true);
    f.manifest = m => {
      Object.assign(m.files[1], {name:"Bonus.mkv", path:"Season 1/Bonus.mkv"});
      return new Response(JSON.stringify(m));
    };
    await press();
    const confirm = '[data-action="confirm-torrent-file"]';
    assert.ok(f.detail.querySelector(confirm));
    held.release();
    await retry;
    await press(confirm);
    assert.deepEqual(f.starts, [94]);
    assert.equal(f.creates.length, 1);
  });
}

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
  progress({ payload: { sessionId: "1", positionMs: 10000, durationMs: 100000 } });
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
      progress({ payload: { sessionId: "1", positionMs: 10000, durationMs: 100000 } });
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

test("only an identified standalone movie can resolve a sole video and a direct URL stays in the webview", async () => {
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
  f.manifest = () => Response.json(filmFiles("Film.mkv"));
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
    globalThis.window = viewerWindow;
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
  assert.equal(handle({action:"sources"}), true);
  assert.ok(f.player.querySelector(".pb-source"));
  assert.equal(native.dismissNativeBrowser(), true);
  assert.equal(f.player.querySelector(".pb-overlay"), null);
  assert.equal(document.activeElement.id, "pl-sources");
  for (const action of ["tracks","previous"]) assert.equal(handle({action}), false);
  assert.equal(handle({action:"info"}), true);
  assert.ok(f.player.querySelector(".pl-info")?.contains(document.activeElement));
  assert.equal(handle({action:"seekForward",multiplier:1}), false);
  assert.equal(handle({action:"select"}), true);
  assert.equal(f.player.querySelector(".pl-info"), null);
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
  assert.ok(f.player.querySelector('[data-native-action="info"]').hidden, "a failed player cannot report a decoder");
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

for (const [loss, action] of [
  ["markup", "keyboard"], ["markup", "escape"], ["markup", "next"], ["markup", "pause"],
  ["markup", "close"], ["markup", "seek"], ["markup", "gamepad"], ["hidden", "next"],
  ["bridge", "keyboard"], ["bridge", "next"], ["profile", "next"], ["profile", "pause"],
]) {
  test("retired native input stays inert after losing " + loss + " for " + action, async () => {
    const f = await setup();
    await press();
    const click = f.player.onclick;
    const handle = native.nativeGamepadTarget();
    const target = f.player.querySelector('[data-native-action="' + action + '"]');
    if (action === "seek") document.body.dispatchEvent(keydown("l", { code: "KeyL" }));
    if (loss === "markup") f.player.innerHTML = f.player.innerHTML;
    if (loss === "hidden") f.player.classList.add("hidden");
    if (loss === "bridge") globalThis.__TAURI__.core.invoke = async () => {};
    if (loss === "profile") f.profile.nativeBinding = "changed";
    await pollStatus();
    const html = f.player.innerHTML, commands = f.commands.slice();
    let event;
    if (action === "keyboard") event = keydown("n", { code: "KeyN" });
    if (action === "escape") event = keydown("Escape");
    if (action === "seek") event = new FakeEvent("keyup", { key: "l", code: "KeyL", bubbles: true });
    if (event) document.body.dispatchEvent(event);
    else if (action === "gamepad") assert.equal(handle({ action: "next" }), false);
    else click({ target });
    await flush();
    assert.deepEqual(f.requests, ["tt9:1:1"]);
    assert.deepEqual(f.commands, commands);
    assert.equal(f.player.innerHTML, html);
    assert.ok(!event?.defaultPrevented);
  });
}

for (const loss of ["bridge", "markup", "stopped"]) {
  test("a pending native Next cannot publish after losing " + loss, async () => {
    const f = await setup();
    await press();
    const lookup = later();
    f.rows = () => lookup.promise;
    f.player.onclick({ target: f.player.querySelector('[data-native-action="next"]') });
    await flush();
    assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
    if (loss === "bridge") globalThis.__TAURI__.core.invoke = async () => {};
    if (loss === "markup") f.player.innerHTML = "<b>Replacement</b>";
    if (loss === "stopped") {
      f.readStatus = () => ({ state: "idle", reason: "stopped" });
      await pollStatus();
    }
    // A browser-playable row remains visible even if the torrent bridge disappears.
    lookup.release(rows(direct));
    await flush();
    await flush();
    assert.equal(f.detail.querySelector('[data-action="play-stream"]'), null);
  });
}

for (const loss of ["bridge", "markup"]) {
  test("a natural native stop cannot pass Next to a replacement " + loss, async () => {
    const f = await setup();
    await press();
    await finish();
    if (loss === "bridge") globalThis.__TAURI__.core.invoke = async () => {};
    if (loss === "markup") f.player.innerHTML = "<b>Replacement</b>";
    await complete();
    assert.deepEqual(f.requests, ["tt9:1:1"]);
  });
}

test("a pending pause cannot relabel new controls under the same native host", async () => {
  const f = await setup();
  await press();
  f.pause = later();
  f.player.onclick({ target: f.player.querySelector('[data-native-action="pause"]') });
  f.player.innerHTML = '<button data-native-action="pause">Replacement</button><p data-native-status></p>';
  f.pause.release();
  await flush();
  assert.equal(f.player.querySelector("button").textContent, "Replacement");
});

for (const loss of ["playing", "failed"]) {
  test("an old Back cannot stop a second native file after " + loss, async () => {
    const f = await setup();
    await press();
    if (loss === "failed") {
      f.status = "failed";
      await pollStatus();
    }
    const click = f.player.onclick, target = f.player.querySelector('[data-native-action="close"]');
    assert.equal(await desktop.playTorrent(torrent), true);
    const commands = f.commands.slice();
    document.body.dispatchEvent(keydown("Escape"));
    click({ target });
    await flush();
    assert.deepEqual(f.commands, commands);
    assert.ok(desktop.nativePlaybackActive());
  });
}

test("Back still dismisses an overlay when its native bridge disappears", async () => {
  const f = await setup();
  await press();
  delete globalThis.__TAURI__;
  await pollStatus();
  f.player.onclick({ target: f.player.querySelector('[data-native-action="close"]') });
  await flush();
  assert.ok(f.player.classList.contains("hidden"));
});

test("desktop EOF and late Next during stop and lookup request one episode", async () => {
  const f = await setup();
  await press();
  const next = f.player.onclick, target = f.player.querySelector('[data-native-action="next"]');
  const lookup = later();
  f.rows = () => lookup.promise;
  await finish();
  next({ target });
  await complete();
  next({ target });
  await flush();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
  lookup.release(rows());
  await flush();
  await flush();
  await press('[data-action="play-stream"]');
  next({ target });
  await flush();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
  assert.deepEqual(f.starts, [75, 75]);
});

for (const action of ["finish", "close", "replace"]) {
  test("a pending drawer episode lookup belongs to the native file through " + action, async () => {
    const f = await setup();
    await press();
    const lookup = later();
    f.rows = () => lookup.promise;
    f.player.querySelector("#pl-browse").click();
    const third = f.player.querySelectorAll(".pb-episode")[2];
    third.onclick();
    assert.deepEqual(f.requests, ["tt9:1:1"], "only reveal on first tap");
    third.onclick();
    await flush();
    assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:3"]);
    if (action === "finish") { await finish(); await complete(); }
    else if (action === "close") await native.closeNative();
    else await native.playNative(torrent, "Replacement");
    lookup.release(rows());
    await flush();
    await flush();
    assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:3"]);
    if (action === "finish") {
      await press('[data-action="play-stream"]');
      assert.deepEqual(f.starts, [75, 75]);
    } else {
      assert.equal(f.detail.querySelector('[data-action="play-stream"]'), null);
      if (action === "replace") assert.match(f.player.textContent, /Replacement/);
    }
  });
}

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
  f.player.onclick({target:f.player.querySelector('[data-native-action="close"]')});
  await flush();
  assert.ok(f.player.classList.contains("hidden"), "Back still closes the failed start");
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
        globalThis.window = viewerWindow;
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

const filmLink = "#/watch/movie/tt5?t=6";
const filmChoice = '[data-action="choose-movie-file"]';
const filmFiles = (...names) => ({infoHash:torrent.infoHash,files:names.map((name,i)=>({
  path:"Title/"+name,name,length:1000,offset:i*1000,
}))});
async function filmSource(...names) {
  const f = await setup();
  const row = {...unindexed};
  f.rows = async () => rows(row);
  const files = filmFiles(...names);
  f.manifest = () => Response.json(files);
  await open(filmLink);
  assert.deepEqual(f.creates, [], "browsing never prepares a torrent");
  return {f, files, row};
}

test("episode packs keep the selected edition through 100 file orders, even under sample-labelled folders", async () => {
  const f = await setup(episodeLink);
  const video = {id:"tt9:1:2", season:1, episode:2};
  const signal = new AbortController().signal;
  const target = "The.Sampler.S01E02.resampled.mkv", alternate = "Show.S01E02.720p.mkv";
  const permutations = new Set();
  for (let i = 0; i < 100; i++) {
    const choices = [target, alternate, "Show.S01E02.SampleClip.mkv", "Show.S01E03.mkv", "Cover.png"];
    const order = [];
    let rank = i * 53 % 120;
    while (choices.length) {
      const n = choices.length;
      order.push(...choices.splice(rank % n, 1));
      rank = Math.floor(rank / n);
    }
    permutations.add(order.join("/"));
    const pack = filmFiles(...order);
    for (const [index, row] of pack.files.entries()) {
      row.index = index;
      row.path = (i % 2 ? "Sample Pack" : "sample") + "/Season 1/" + row.name;
    }
    f.manifest = () => Response.json(pack);
    const selected = {...torrent, fileIdx:order.indexOf(target)};
    const proof = await desktop.checkEpisodeFile(selected, video, signal, "Sample Pack/" + target);
    assert.equal(proof?.index, selected.fileIdx);
    assert.equal(proof.path, pack.files[selected.fileIdx].path);
    assert.equal(proof.needsChoice, false);
    assert.equal(proof.permits(selected, video.id), true);
    assert.equal(proof.permits({...selected,fileIdx:order.indexOf(alternate)}, video.id), false);
    assert.equal(await desktop.checkEpisodeFile(selected, video, signal, alternate), null);
  }
  assert.equal(permutations.size,100);
  assert.deepEqual(f.starts, []);
});

test("movie and episode manifests enforce independent byte and file limits before selection", async () => {
  const f = await setup(episodeLink);
  const signal = new AbortController().signal;
  const video = {id:"tt9:1:1",season:1,episode:1}, movie = {type:"movie",id:"tt5"};
  for (const delta of [-1, 0, 1]) {
    for (const kind of ["episode", "confirm", "movie", "indexed movie"]) {
      const episode = kind === "episode" || kind === "confirm";
      const name = kind === "episode" ? "S01E01.mkv" : "Feature.mkv";
      const source = kind === "movie" ? unindexed : torrent;
      const check = async () => episode
        ? desktop.checkEpisodeFile(source, video, signal)
        : (await desktop.checkMovieFiles(source, movie, signal))[0];
      const files = filmFiles("cover.jpg",name);
      files.files.length = 4096 + delta;
      files.files.fill({name:"readme.txt",length:1},2);
      f.manifest = () => Response.json(files);
      const count = await check();
      assert.equal(count?.index, delta > 0 ? undefined : 1, kind+" file count "+delta);
      if (count) assert.equal(count.needsChoice, kind === "confirm");
      const head = JSON.stringify({...filmFiles("cover.jpg",name),note:"é"});
      const padded = head + " ".repeat(1024 * 1024 + delta - Buffer.byteLength(head));
      f.manifest = () => new Response(padded);
      assert.equal((await check())?.index, delta > 0 ? undefined : 1, kind+" UTF-8 bytes "+delta);
    }
  }
  assert.deepEqual(f.urls, []);
});

test("an impossible file index is refused before either manifest request", async () => {
  const f = await setup();
  const signal = new AbortController().signal;
  for (const fileIdx of [4096, 0xffff_ffff]) {
    const file = {...torrent,fileIdx};
    assert.equal(await desktop.checkEpisodeFile(file,{id:"tt9:1:1",season:1,episode:1},signal),null);
    assert.deepEqual(await desktop.checkMovieFiles(file,{type:"movie",id:"tt5"},signal),[]);
  }
  assert.deepEqual(f.creates,[]);
});

for (const kind of ["episode", "movie", "indexed movie"]) {
  test(kind+" excludes sample basenames before confirmation, launch or link consumption", async () => {
    const f = await setup();
    const source = kind === "movie" ? {...unindexed} : {...torrent};
    f.rows = async () => rows(source);
    const episode = kind === "episode";
    await open(episode ? episodeLink : filmLink);
    const stem = episode ? "Show.S01E01" : "Movie";
    const samples = ["sample12", "01sample", "Samples", "SampleClip", "sample720p", "Ｓａｍｐｌｅ０１", "sampleNN",
      "SampleClip01", "4KSample", "Sample4K"];
    for (const token of samples) {
      const pack = filmFiles(kind === "movie" ? "Cover.jpg" : stem+".mkv", stem+"."+token+".mkv");
      f.manifest = () => Response.json(pack);
      await press();
      assert.deepEqual(f.starts, [],token);
      assert.deepEqual(f.addresses, [],token);
      assert.equal(f.detail.querySelector(filmChoice), null);
      assert.equal(f.detail.querySelector('[data-action="confirm-torrent-file"]'),null);
    }
    const clean = filmFiles("Cover.jpg",stem+".The.Sampler.resampled.mkv");
    clean.files[1].path = "Sample Pack/"+clean.files[1].name;
    f.manifest = () => Response.json(clean);
    await press();
    assert.deepEqual(f.starts, [episode ? 94 : 6]);
    assert.equal(f.creates.length, samples.length + 1);
    assert.ok(f.urls[0].endsWith("/1"));
  });
}

test("a sample joined to episode digits or resolution never becomes a playable edition", async () => {
  const f = await setup();
  const signal = new AbortController().signal;
  const video = {id:"tt9:1:2",season:1,episode:2}, movie = {type:"movie",id:"tt5"};
  const file = name => { f.manifest = () => Response.json(filmFiles("Cover.jpg", name)); };
  const admitted = [];
  for (const name of ["Show.S01E02Sample.mkv", "Show.S01E02.1080pSample.mkv",
    "Show.WEB.1080pSample.S01E02.mkv", "Show.S01E02.Cut2Sample.mkv",
    "Show.4KSample.S01E02.mkv", "Show.Sample4K.S01E02.mkv", "Show.SampleClip01.S01E02.mkv"]) {
    file(name);
    if (await desktop.checkEpisodeFile(torrent,video,signal)) admitted.push(name);
  }
  for (const name of ["Movie.Cut2Sample.mkv", "Movie.1080pSample.mkv", "Film.4KSample.mkv",
    "Film.Sample4K.mkv", "Film.SampleClip01.mkv"]) {
    file(name);
    for (const source of [torrent,unindexed]) {
      if ((await desktop.checkMovieFiles(source,movie,signal)).length) admitted.push(name);
    }
  }
  assert.deepEqual(admitted,[]);
  file("Show.1080pSampler.4KSampler.resampled.S01E02.mkv");
  assert.equal((await desktop.checkEpisodeFile(torrent,video,signal))?.needsChoice,false);
  file("Movie.Cut2Sampler.resampled.mkv");
  assert.equal((await desktop.checkMovieFiles(torrent,movie,signal))[0]?.needsChoice,false);
});

test("episode selection validates each positional entry, keeping artwork, zero bytes and Unicode filenames", async () => {
  const f = await setup();
  const signal = new AbortController().signal;
  const video = {id:"tt9:1:2",season:1,episode:2};
  const check = async (files,fileIdx = 1) => {
    f.manifest = () => Response.json({infoHash:torrent.infoHash,files});
    return desktop.checkEpisodeFile({...torrent,fileIdx},video,signal);
  };
  const film = {name:"Show.S01E02.mkv",length:1};
  const artwork = {name:"Cover.jpg",path:"📀/Cover.jpg",offset:0,length:1024};
  const empty = {name:"README",path:"📀/README",offset:1024,length:0};
  const episode = {name:"Show.🎥.S01E02.mkv",path:"📀/Show.🎥.S01E02.mkv",offset:1024,length:1024};
  const selected = await check([artwork,empty,episode],2);
  assert.equal(selected?.index,2);
  assert.equal(selected.path,episode.path);
  assert.equal(selected.needsChoice,false);
  assert.equal((await check([{name:"Cover.jpg",length:0},film]))?.index,1);
  const admitted = [];
  for (const [reason,files] of [
    ["null sibling",[null,film]], ["array sibling",[[],film]], ["missing name",[{length:1},film]],
    ["invalid offset",[{...artwork,offset:-1},film]], ["invalid length",[{...artwork,length:1.5},film]],
    ["overlarge range",[{...artwork,offset:Number.MAX_SAFE_INTEGER},film]],
    ["mismatched sibling",[{...artwork,path:"Other.jpg"},film]], ["malformed path",[artwork,film,{...empty,path:"../README"}]],
    ["broken sibling",[{name:"\ud800.jpg",length:1},film]], ["broken filename",[artwork,{...film,name:"\udc00.S01E02.mkv"}]],
    ["broken folder",[artwork,{...film,path:"\ud800/"+film.name}]],
  ]) {
    if (await check(files)) admitted.push(reason);
  }
  assert.deepEqual(admitted,[]);
});

test("an indexed film checks the precise slot before changing playback, never substituting a sibling", async () => {
  const {f,row,files} = await filmSource("Other.mkv","Feature.mkv");
  row.fileIdx = 1;
  for (const invalid of [
    () => Response.json({...files,infoHash:"b".repeat(40)}),
    () => Response.json(filmFiles("Feature.mkv")),
    () => Response.json(filmFiles("Feature.mkv", "notes.txt")),
    () => Response.json({...files,files:[{...files.files[0],fileIdx:1},files.files[1]]}),
    () => Response.json(files,{status:206}),
  ]) {
    f.manifest = invalid;
    await press();
    assert.deepEqual(f.urls,[]);
    assert.deepEqual(f.addresses,[]);
    assert.equal(f.detail.querySelector(filmChoice),null);
  }
  f.manifest = () => Response.json(files);
  row.behaviorHints = {filename:"Other.mkv"};
  await press();
  assert.equal(f.detail.querySelector(filmChoice),null);
  assert.deepEqual(f.addresses,[]);
  delete row.behaviorHints;
  row.title = "Other.mkv\n1080p";
  await press();
  assert.deepEqual(f.urls,[]);
  assert.deepEqual(f.addresses,[]);
  delete row.title;
  const gate = later();
  f.manifest = async () => { await gate.promise; return Response.json(files); };
  const pending = press();
  await flush();
  row.fileIdx = 0;
  gate.release();
  await pending;
  assert.deepEqual(f.urls,[]);
  assert.deepEqual(f.addresses,[]);
  const before = f.creates.length;
  await press();
  assert.deepEqual(f.starts,[6]);
  assert.equal(f.creates.length,before+1);
  assert.ok(f.urls[0].endsWith("/0"));
});

test("a local movie uses its sole full video at the original index with one create and one resume", async () => {
  const {f} = await filmSource("sample.mkv", "movie.srt", "Film.1080p.mkv", "Title.Trailer.mp4");
  await press();
  assert.deepEqual(f.urls.map(url=>url.split("/").pop()),["2"]);
  assert.deepEqual(f.starts,[6]);
  assert.equal(f.creates.length,1);
  assert.equal(f.detail.querySelector(filmChoice),null);
});

test("movie editions keep their original indices and require a deliberate current choice", async () => {
  const {f,row} = await filmSource("Movie.720p.mp4", "Preview.MKV", "Other & <cut>.mkv");
  await press();
  const choices=f.detail.querySelectorAll(filmChoice);
  assert.equal(choices.length,2);
  assert.match(f.detail.innerHTML,/Other &amp; &lt;cut&gt;/);
  assert.doesNotMatch(f.detail.textContent,/Preview\.MKV|Title\//);
  assert.deepEqual(f.addresses,[]);
  assert.deepEqual(f.starts,[]);
  await handleDetailClick(choices[1]);
  await handleDetailClick(choices[0]);
  assert.deepEqual(f.urls.map(url=>url.split("/").pop()),["2"]);
  assert.deepEqual(f.starts,[6]);
  assert.equal(f.creates.length,1);
  assert.equal("fileIdx" in row,false);
});

test("an unverified film never guesses zero or spends the viewer's time, and can be retried",async()=>{
  const {f}=await filmSource("sample.mov");
  for (const bad of [
    () => new Response("no", {status:503}), () => new Response("broken"),
    () => Response.json(filmFiles("Sample.MKV","Extras/bonus.mp4","movie.srt")),
    () => Response.json(filmFiles("movie.srt")), () => Response.json(filmFiles("trailer-2.mp4")),
    () => Response.json({...filmFiles("Film.mkv"),infoHash:"b".repeat(40)}),
    ...[ {index:2},{fileIdx:"0"},{length:0},{length:0.1},{offset:-1},{path:"../Film.mkv"},
         {path:"other.mkv"},{path:"\u202e/Film.mkv"} ].map(change=>()=>{
      const m=filmFiles("Film.mkv"); Object.assign(m.files[0], change); return Response.json(m);
    }),
  ]) {
    f.manifest=bad;
    await press();
    assert.deepEqual(f.urls,[]);
    assert.deepEqual(f.addresses,[]);
    assert.equal(f.detail.querySelector(filmChoice),null);
  }
  f.manifest=()=>Response.json(filmFiles("Film.mkv"));
  await press();
  assert.deepEqual(f.starts,[6]);
  assert.ok(f.urls[0].endsWith("/0"));
});

test("a dedicated sample directory alone cannot launch an unindexed movie", async()=>{
  const {f,files}=await filmSource("Film.mkv");
  files.files[0].path="sample/Film.mkv";
  await press();
  assert.deepEqual(f.starts,[]);
  assert.deepEqual(f.addresses,[]);
  await press(filmChoice);
  assert.deepEqual(f.starts,[6]);
  assert.ok(f.urls[0].endsWith("/0"));
});

test("display counts do not make an indexed film change resolution", async()=>{
  const {f,row}=await filmSource("Cover.jpg","Film.1080p.mp4");
  row.fileIdx=1;
  const check = async fields => {
    const source = {...row,...fields};
    const [choice] = await desktop.checkMovieFiles(source,{type:"movie",id:"tt5"},new AbortController().signal);
    assert.equal(choice?.index,1);
    return choice.needsChoice;
  };
  for (const name of ["Film 1080p 👤 2160", "Film 1080p Seeds: 2160", "Seeders 2160",
    "Film 1080p Peers: 1440", "Film 1080p Leechers 720", "Film 1080p Seeds\n2160",
    "Film 1080p 👤️:\r\n2160", "Film 1080p 2160 peers", "Film 1080p 1440 leechers",
    "Film 1080p 2160 seeders 7 peers", "Film 1080p 2160 MiB", "Film 1080p 720.5 GiB",
    "Film 1080p 720 KB", "Film 1080p 2160 KiB", "Film 1080p 1440 TB", "Film 1080p 720 TiB",
    "Film 1080p 1440 × 1080", "Film 1080p 2160 x 1080p"]) {
    assert.equal(await check({name}),false,name);
  }
  for (const fields of [
    {name:"Film 720p Seeders 1080"}, {name:"Film 2160p 👤 1080"},
    {name:"Film 1080p Seeds: 2160p"}, {name:"Film 1080p 👤 2160x720"},
    {name:"Film 1080p 👤️ 2160p"}, {name:"Film 1080p 720p 2160 MiB"},
    {name:"Film 1080p 👤️ 2160 x 720"}, {name:"Film 1080p 720 Seeds: 120"},
    {name:"Film 1080p 2160",title:"MiB"}, {name:"Film 1080p Seeds:",title:"2160"}, {title:"Film 1080p Seeds 123",description:"720p"},
    {name:"Film 1080p Seeds: 2160",behaviorHints:{filename:"720p/Film.1080p.mp4"}},
  ]) {
    assert.equal(await check(fields),true,JSON.stringify(fields));
  }
  row.name="Film 1080p 👤️ 2160 | 1440 MiB";
  const before=f.creates.length;
  await press();
  assert.deepEqual(f.starts,[6]);
  assert.equal(f.creates.length,before+1);
  assert.equal(f.detail.querySelector(filmChoice),null);
});

test("movie files keep height conflicts even when their paths resemble display fields", async () => {
  const {files, row} = await filmSource("Film.1080p.mkv");
  const source = {...row, name:"Film 1080p",fileIdx:0};
  const signal = new AbortController().signal;
  const check = async folder => {
    files.files[0].path = folder + "/" + files.files[0].name;
    const [choice] = await desktop.checkMovieFiles(source,{type:"movie",id:"tt5"},signal);
    return [choice?.quality,choice?.needsChoice];
  };
  assert.deepEqual(await check("Seeds 2160"), ["2160p / 1080p",true]);
  assert.deepEqual(await check("Film 2160p 720 MB"), ["2160p / 1080p",true]);
  assert.deepEqual(await check("Film 2160 MB"), ["1080p",false]);
  assert.deepEqual(await check("Film 720 MiB"), ["1080p",false]);
  assert.deepEqual(await check("Film 2160 × 1080"), ["1080p",false]);
  assert.deepEqual(await check("Film 720 x 404"), ["404p / 1080p",true]);
  assert.deepEqual(await check("Film 1080 x264"), ["1080p",false]);
  assert.deepEqual(await check("Film 1080 x265"), ["1080p",false]);
});

test("an indexed film with a different non-standard height still needs confirmation", async () => {
  const {f, row} = await filmSource("Film.720 × 404.mkv");
  row.name = "Film 1080p";
  row.fileIdx = 0;
  await press();
  assert.deepEqual(f.starts, []);
  assert.deepEqual(f.addresses, []);
  assert.ok(f.detail.querySelector(filmChoice));
  await press(filmChoice);
  assert.deepEqual(f.starts, [6]);
});

test("an apparent quality change needs a choice even for a single movie file", async()=>{
  const {f}=await filmSource("Title.720p.mkv");
  await press();
  assert.deepEqual(f.starts,[]);
  await press(filmChoice);
  assert.deepEqual(f.starts,[6]);
});

test("movie file grants do not cross viewer, selected row, listing or cancel boundaries",async()=>{
  const {f,row}=await filmSource("Film.mkv","Film.mp4");
  await press();
  const dismissed=f.detail.querySelector(filmChoice);
  assert.ok(dismissed);
  await press('[data-action="cancel-torrent-file"]');
  await handleDetailClick(dismissed);
  await press();
  const first=f.detail.querySelector(filmChoice);
  await open(filmLink);
  await handleDetailClick(first);
  await press();
  row.fileIdx=0;
  await press(filmChoice);
  delete row.fileIdx;
  await press();
  f.profile.nativeBinding="B";
  await press(filmChoice);
  assert.deepEqual(f.urls,[]);
  assert.deepEqual(f.addresses,[]);
});

test("a late movie manifest cannot replace the player, a changed source or an explicit zero",async()=>{
  const {f,row,files}=await filmSource("trailer.mp4","Feature.mkv");
  const gate=later();
  f.manifest=async()=>{await gate.promise;return Response.json(files);};
  const pending=press();
  await flush();
  row.fileIdx=0;
  gate.release();
  await pending;
  assert.deepEqual(f.urls,[]);
  await press();
  assert.equal(f.creates.length,2);
  assert.ok(f.urls[0].endsWith("/0"));
  const count=f.commands.length;
  await native.playNative(unindexed,"Missing",{item:{id:"film",type:"movie"}});
  assert.equal(f.commands.length,count);
});

test("a movie file grant expires while waiting for the native queue and never defaults on a partial response",async()=>{
  const {f,files,row}=await filmSource("Sample.avi","Film.1080p.mkv");
  f.manifest=()=>Response.json(files,{headers:{"Content-Range":"bytes 0-256/1000"}});
  await press();
  assert.deepEqual(f.urls,[]);
  assert.deepEqual(f.addresses,[]);
  f.manifest=()=>Response.json(files);
  f.delayed=later();
  const pending=press();
  await flush();
  assert.equal(f.stopped,true);
  row.infoHash="b".repeat(40);
  f.delayed.release();
  await pending;
  assert.deepEqual(f.urls,[]);
});

for (const [directory, declared] of [
  ["Archive/720p", undefined], ["Archive/1280×720", "1920x1080/Film.mkv"], ["Archive", "720p/Film.mkv"],
]) {
  test("a movie file cannot conceal contrary quality in a folder or filename " + directory, async()=>{
    const {f,files,row}=await filmSource("Film.mkv");
    files.files[0].path=directory+"/Film.mkv";
    if(declared) row.behaviorHints={filename:declared};
    await press();
    assert.deepEqual(f.starts,[]);
    assert.deepEqual(f.addresses,[]);
    assert.doesNotMatch(f.detail.textContent,/Archive/);
    if(directory !== "Archive") assert.match(f.detail.querySelector(filmChoice).textContent,/720p/);
    await press(filmChoice);
    assert.deepEqual(f.starts,[6]);
    assert.equal(f.creates.length,1);
  });
}

test("movie presentation counts preserve 3D releases while excluding episodes", async () => {
  const {f}=await filmSource("Series.2x04E05.mkv", "Film.2x3D.mkv", "Series.Season.2.Episode.3.mkv");
  await press();
  assert.deepEqual(f.urls.map(url=>url.split("/").pop()), ["1"]);
  assert.equal(f.creates.length,1);
});

for (const [tag, quality] of [["2x4K.WEB", "2160p"], ["2x720p", "720p"]]) {
  test("a competing movie presentation " + tag + " requires a choice", async () => {
    const {f}=await filmSource("Feature."+tag+".mkv");
    await press();
    assert.deepEqual(f.starts, []);
    assert.ok(f.detail.querySelector(filmChoice)?.textContent.includes(quality));
    await press(filmChoice);
    assert.deepEqual(f.starts, [6]);
    assert.equal(f.creates.length, 1);
  });
}

test("even null archive keys preclude a native file and any torrent command", async () => {
  const f=await setup(), before=f.commands.slice();
  for(const key of ["rarUrls","zipUrls","7zipUrls","tgzUrls","tarUrls"]) {
    const row={...torrent,[key]:null};
    assert.equal(desktop.torrentFile(row),null);
    assert.equal(await desktop.playTorrent(row),false);
  }
  assert.deepEqual(f.commands,before);
});

test("desktop info requests only the current session, separates opened audio and drops stale replies", async () => {
  const f = await setup();
  await press();
  const requests = [];
  const sample = {
    "file-format": "matroska,webm", "video-format": "hevc", "video-params": { w: 3840, h: 2160, gamma: "pq" },
    "hwdec-current": "videotoolbox", "container-fps": 23.976, "frame-drop-count": 3, "video-bitrate": 8_500_000,
    "audio-codec-name": "truehd", "audio-params": { "channel-count": 8, samplerate: 48000, format: "floatp" },
    "current-ao": "coreaudio", "audio-out-params": { "channel-count": 2, samplerate: 44100, format: "float" },
    "audio-device": "name-secret", "audio-spdif": "truehd", "current-vo": "https://secret.invalid",
  };
  const receipt = (sessionId, details) => ({ state: "playing", sessionId, details });
  let reply = receipt("1", sample);
  f.readStatus = args => { requests.push(args); return reply; };
  await pollStatus();
  assert.equal(requests[0]?.detailsFor, undefined);
  const button = f.player.querySelector('[data-native-action="info"]');
  assert.ok(button);
  f.player.onclick({ target: button });
  await flush();
  await pollStatus();
  const panel = f.player.querySelector(".pl-info");
  assert.ok(panel?.contains(document.activeElement));
  assert.equal(requests.at(-1)?.detailsFor, "1");
  assert.match(panel.textContent, /HEVC/);
  assert.match(panel.textContent, /3840 × 2160/);
  assert.match(panel.textContent, /23\.976 fps/);
  assert.match(panel.textContent, /Hardware.*videotoolbox/i);
  assert.match(panel.textContent, /TrueHD.*8 ch.*48 kHz/);
  assert.match(panel.textContent, /CoreAudio.*2 ch.*44\.1 kHz.*PCM/i);
  assert.match(panel.textContent, /8\.5 Mb\/s/);
  assert.doesNotMatch(panel.textContent, /secret|passthrough|Atmos|https/i);
  reply = receipt("2", sample);
  await pollStatus();
  assert.doesNotMatch(panel.textContent, /HEVC|TrueHD/, "a foreign reply clears the previous sample");
  reply = receipt("1", { "video-params": { w: 640, h: 360 }, "hwdec-current": "no" });
  await pollStatus();
  assert.match(panel.textContent, /Software/);
  assert.doesNotMatch(panel.textContent, /3840|8 ch|CoreAudio/i);
  reply = receipt("1", { "current-ao": "coreaudio", "audio-out-params": {
    "channel-count": 2, channels: "7.1", samplerate: 48000, format: "s16",
  }, "video-params": { w: -1, h: 2160 }, "hwdec-current": "no", "audio-spdif": "truehd" });
  await pollStatus();
  assert.match(panel.textContent, /2 ch.*48 kHz.*PCM/);
  assert.doesNotMatch(panel.textContent, /7\.1|2160|Software|truehd/i, "reject a contradictory layout and absent decoder");
  reply = receipt("1", { "current-ao": "null", "audio-out-params": {
    "channel-count": 2, samplerate: 48000, format: "spdif-truehd",
  } });
  await pollStatus();
  assert.match(panel.textContent, /silent/);
  assert.doesNotMatch(panel.textContent, /SPDIF|PCM|TrueHD/i);
  const delayed = later();
  reply = delayed.promise;
  const waiting = pollStatus();
  assert.equal(native.dismissNativeBrowser(), true);
  delayed.release(receipt("1", sample));
  await waiting;
  assert.equal(f.player.querySelector(".pl-info"), null);
  assert.equal(document.activeElement, button);
  await pollStatus();
  assert.equal(requests.at(-1)?.detailsFor, undefined);
  assert.equal(desktop.nativePlaybackActive(), true);
});

test("a native S/PDIF carrier never proves the decoded channels, sample rate or speaker layout", async () => {
  const f = await setup();
  await press();
  const carrier = { format: "spdif-truehd", "channel-count": 8, channels: "7.1", samplerate: 192000 };
  const pcm = { format: "s16", "channel-count": 2, channels: "stereo", samplerate: 44100 };
  const sample = { "audio-codec-name": "truehd", "current-ao": "coreaudio",
    "audio-params": carrier, "audio-out-params": carrier };
  f.readStatus = () => ({ state: "playing", sessionId: "1", details: sample });
  const button = f.player.querySelector('[data-native-action="info"]');
  f.player.onclick({ target: button });
  await flush();
  const panel = f.player.querySelector(".pl-info");
  assert.match(panel.textContent, /TrueHD/);
  assert.doesNotMatch(panel.textContent, /Decoded audio|Opened audio|8 ch|7\.1|192 kHz|PCM|Atmos|passthrough/i);
  assert.match(panel.textContent, /Input carrier.*SPDIF-TRUEHD.*Output carrier.*SPDIF-TRUEHD/);
  sample["audio-params"] = pcm;
  await pollStatus();
  assert.match(panel.textContent, /Decoded audio.*2 ch.*stereo.*44\.1 kHz.*Output carrier.*SPDIF-TRUEHD/);
  assert.doesNotMatch(panel.textContent, /Input carrier|Opened audio|8 ch|7\.1|192 kHz/);
  sample["audio-params"] = carrier;
  sample["audio-out-params"] = pcm;
  await pollStatus();
  assert.match(panel.textContent, /Input carrier.*SPDIF-TRUEHD.*Opened audio.*2 ch.*44\.1 kHz.*PCM/);
  assert.doesNotMatch(panel.textContent, /Output carrier|Decoded audio|8 ch|7\.1|192 kHz/);
  for (const format of ["spdif-unknown", undefined, "opaque-private"]) {
    sample["audio-params"] = sample["audio-out-params"] = { ...carrier, format };
    await pollStatus();
    assert.doesNotMatch(panel.textContent, /carrier|Decoded audio|Opened audio|8 ch|7\.1|192 kHz|PCM|private|spdif/i);
  }
});

test("desktop Next closes playback info before lookup and ignores any late measurements", async () => {
  const f = await setup();
  await press();
  const requests = [];
  const sample = { state: "playing", sessionId: "1", details: { "video-format": "hevc" } };
  let reply = sample;
  f.readStatus = args => { requests.push(args?.detailsFor); return reply; };
  f.player.onclick({ target: f.player.querySelector('[data-native-action="info"]') });
  await flush();
  const panel = f.player.querySelector(".pl-info");
  assert.match(panel.textContent, /HEVC/);
  const lookup = later(), delayed = later();
  f.rows = () => lookup.promise;
  reply = delayed.promise;
  const waiting = pollStatus();
  try {
    f.player.onclick({ target: f.player.querySelector('[data-native-action="next"]') });
    assert.equal(panel.isConnected, false, "retire the current file's panel immediately");
    await flush();
    assert.equal(f.requests.length, 2);
    delayed.release(sample);
    await waiting;
    await flush();
    reply = sample;
    await pollStatus();
    await pollStatus();
    assert.deepEqual(requests, ["1", "1", undefined, undefined]);
    assert.equal(f.player.querySelector(".pl-info"), null);
    assert.equal(desktop.nativePlaybackActive(), true, "the current episode still plays during the lookup");
  } finally {
    delayed.release(sample);
    lookup.release([]);
    await flush();
  }
});

test("remote drawer seating keeps an unwatched episode covered until an intentional focus", async t => {
  const f = await setup();
  await press();
  const focus = FakeElement.prototype.focus;
  t.mock.method(FakeElement.prototype, "focus", function (...args) {
    const prior = document.activeElement;
    if (prior === this) return;
    prior?.onblur?.();
    focus.apply(this, args);
    this.onfocus?.({ relatedTarget: prior });
  });
  f.player.querySelector("#pl-browse").click();
  const [, next, third] = f.player.querySelectorAll(".pb-episode");
  assert.equal(document.activeElement, next);
  assert.ok(next.querySelector(".pb-concealed"));
  next.onfocus({ relatedTarget: null });
  assert.ok(next.querySelector(".pb-concealed"), "a delayed window focus must not reveal the seat");
  third.focus();
  assert.equal(third.querySelector(".pb-concealed"), null);
  next.focus();
  assert.equal(next.querySelector(".pb-concealed"), null);
  assert.ok(third.querySelector(".pb-concealed"));
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

test("the native gamepad follows reordered Sources and Down still opens the episode drawer", async () => {
  const key = "vortx.web.player.native-actions.v1";
  const f = await setup();
  localStorage.setItem(key, JSON.stringify({ bar: ["info", "sources"], more: [] }));
  try {
    await press();
    const handle = native.nativeGamepadTarget();
    const sources = f.player.querySelector(".native-transport #pl-sources");
    assert.ok(sources);
    f.player.querySelector('[data-native-action="info"]').focus();
    assert.equal(handle({ action: "moveRight" }), true);
    assert.equal(document.activeElement.id, "pl-sources");
    assert.equal(handle({ action: "select" }), true);
    assert.ok(f.player.querySelector(".pb-sources"));
    assert.equal(native.dismissNativeBrowser(), true);
    assert.equal(document.activeElement, sources);
    assert.equal(handle({ action: "moveDown" }), true);
    assert.ok(f.player.querySelector(".pb-episode"));
    assert.equal(native.dismissNativeBrowser(), true);
    assert.equal(document.activeElement.id, "pl-browse");
    assert.deepEqual(f.requests, ["tt9:1:1"]);
  } finally { localStorage.removeItem(key); }
});

test("native episode search seats the actual Next page and never dispatches lookups from typing or a stale card", async t => {
  const f = await setup("#/detail/series/tt9");
  f.metadata = { id:"tt9", type:"series", name:"Show", videos: [
    ...Array.from({ length:1211 }, (_, i) => ({
      id:"tt9:1:" + (i+1), season:1, episode:i+1, title:"Revelation " + (i+1),
      rating:9.8, thumbnail:"https://art.invalid/story.jpg",
      ...(i === 1000 ? { released:"2999-12-01" } : {}),
    })),
    { id:"other", season:2, episode:14, title:"Autre" },
  ] };
  await open("#/watch/series/tt9?s=1&e=1000");
  await press();
  const focus = FakeElement.prototype.focus;
  t.mock.method(FakeElement.prototype, "focus", function (...args) {
    const prior = document.activeElement;
    if (prior === this) return;
    prior?.onblur?.();
    focus.apply(this, args);
    this.onfocus?.({ relatedTarget: prior });
  });
  const find = selector => f.player.querySelector(selector);
  const cards = () => f.player.querySelectorAll(".pb-episode");
  const filter = text => {
    const field = find(".episode-query");
    field.focus();
    field.value = text;
    field.dispatchEvent(new FakeEvent("input", { bubbles:true }));
    return field;
  };
  const opener = find("#pl-browse");
  opener.click();
  assert.equal(cards().length, 100);
  assert.match(document.activeElement.textContent, /S1 E1002/);
  assert.ok(document.activeElement.querySelector(".pb-concealed"));
  assert.doesNotMatch(document.activeElement.innerHTML, /9\.8|story.jpg/);
  const old = document.activeElement;
  document.activeElement.dispatchEvent(keydown("ArrowUp"));
  assert.equal(document.activeElement.dataset.episodePage, "10");
  document.activeElement.dispatchEvent(keydown("ArrowUp"));
  assert.equal(document.activeElement, find(".episode-query"));
  const field = filter("revelation 1002");
  assert.equal(cards().length, 0);
  assert.match(find(".episode-status").textContent, /no matching episodes/i);
  field.dispatchEvent(keydown("ArrowDown"));
  assert.ok(document.activeElement === find(".episode-clear"), "a remote can clear a search with no results");
  document.activeElement.click();
  assert.ok(document.activeElement === field);
  assert.equal(field.value, "");
  for (const key of ["n", "k", " ", "ArrowRight", "Backspace"]) {
    const event = keydown(key);
    field.dispatchEvent(event);
    assert.equal(event.defaultPrevented, false, key);
  }
  filter("S1E1001");
  assert.equal(cards()[0].getAttribute("aria-disabled"), "true");
  cards()[0].onclick(); cards()[0].onclick();
  filter("s02e014");
  assert.equal(cards().length, 1);
  assert.match(cards()[0].textContent, /S2 E14/);
  old.onclick(); old.onclick();
  assert.deepEqual(f.requests, ["tt9:1:1000"]);
  field.dispatchEvent(keydown("Escape"));
  assert.equal(field.value, "");
  assert.equal(cards().length, 100);
  assert.ok(cards().some(card => /S1 E1002/.test(card.textContent)));
  find('[data-episode-page="0"]').click();
  assert.match(cards()[0].textContent, /S1 E1/);
  filter("#14");
  assert.match(cards()[0].textContent, /S1 E14/);
  for (const key of ["ArrowLeft", "ArrowRight"]) {
    const edit = keydown(key);
    field.dispatchEvent(edit);
    assert.equal(edit.defaultPrevented, false);
    assert.ok(document.activeElement === field);
  }
  field.dispatchEvent(keydown("ArrowUp"));
  assert.ok(document.activeElement === find(".episode-clear"), "a remote can clear a matching search");
  document.activeElement.dispatchEvent(keydown("ArrowUp"));
  assert.ok(document.activeElement === find(".pb-close"), "Close is reachable beyond Clear");
  field.focus();
  field.dispatchEvent(keydown("ArrowUp"));
  document.activeElement.click();
  assert.ok(document.activeElement === field);
  assert.equal(field.value, "");
  filter("#14");
  field.dispatchEvent(keydown("ArrowDown"));
  assert.equal(document.activeElement, cards()[0]);
  assert.equal(native.dismissNativeBrowser(), true);
  assert.equal(document.activeElement, opener);
  assert.deepEqual(f.requests, ["tt9:1:1000"]);
  for (const key of ["Enter", "Select", " "]) {
    const held = keydown(key, { repeat: true });
    document.activeElement.dispatchEvent(held);
    assert.equal(held.defaultPrevented, true, "holding OK cannot reopen the drawer");
  }
  opener.click();
  assert.equal(find(".episode-query").value, "");
  assert.match(document.activeElement.textContent, /S1 E1002/);
  filter("2x14");
  const chosen = cards()[0];
  chosen.onclick(); chosen.onclick();
  await flush();
  assert.deepEqual(f.requests, ["tt9:1:1000","other"]);
});

test("a lost native viewer retires the open search before a delayed profile notification", async () => {
  const f = await setup();
  await press();
  f.player.querySelector("#pl-browse").click();
  const field = f.player.querySelector(".episode-query"), old = f.player.querySelectorAll(".pb-episode")[2];
  field.value = "3";
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  f.account++;
  field.value = "1";
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.ok(!f.player.querySelector(".pb-overlay"));
  old.onclick(); old.onclick();
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

test("opening Browse by pointer also seats Next and changing seasons retires the previous search", async () => {
  const f = await setup("#/detail/series/tt9");
  f.metadata = { id:"tt9", type:"series", name:"Show", videos: [
    { id:"tt9:1:1", season:1, episode:1 }, { id:"tt9:1:2", season:1, episode:2 },
    { id:"tt9:2:2", season:2, episode:2 },
  ] };
  await open();
  await press();
  f.player.querySelector("#pl-browse").dispatchEvent(new FakeEvent("click", { bubbles:true, detail:1 }));
  const choices = () => f.player.querySelectorAll(".pb-episode");
  assert.ok(document.activeElement === choices()[1], "the active remote target is Next");
  assert.ok(document.activeElement.querySelector(".pb-concealed"));
  const field = f.player.querySelector(".episode-query");
  const input = text => {
    field.focus();
    field.value = text;
    field.dispatchEvent(new FakeEvent("input", { bubbles:true }));
  };
  input("2");
  assert.equal(choices().length, 1);
  assert.match(choices()[0].textContent, /S1 E2/);
  const old = choices()[0];
  const season = f.player.querySelectorAll(".pb-rail")[1].querySelectorAll("button")[1];
  season.onclick({ detail:0 });
  assert.equal(field.value, "");
  assert.match(document.activeElement.textContent, /S2 E2/);
  document.activeElement.dispatchEvent(keydown("ArrowDown"));
  assert.ok(document.activeElement === season, "return to the chosen season");
  input("2");
  assert.equal(choices().length, 1);
  assert.match(choices()[0].textContent, /S2 E2/);
  old.onclick(); old.onclick();
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

test("source guidance waits for advancing session-bound native progress, once per selection", async () => {
  const f = await setup("#/watch/movie/tt5");
  const results = [];
  await native.playNative(torrent, "Film", {onSourceStart: outcome => results.push(outcome)});
  await flush();
  assert.deepEqual(results,[]);
  const sample = (sessionId, positionMs) => f.progress({payload:{sessionId,positionMs,durationMs:100000}});
  sample(undefined,1000);
  sample("2",2000);
  sample("1",3000);
  sample("1",3000);
  assert.deepEqual(results,[]);
  sample("1",5300);
  sample("1",7600);
  assert.deepEqual(results,["started"]);
  await native.closeNative();
});

for (const response of ["legacy", "missing", "wrong", "matched"]) {
  test("link failure evidence requires an exact playback session · " + response, async () => {
    const f = await setup("#/watch/movie/tt5", response === "legacy");
    const observed = [];
    await native.playNative(torrent, "Film", { onSourceStart: value => observed.push(value) });
    await flush();
    f.readStatus = () => ({
      state: "failed",
      ...(response === "matched" ? { sessionId: "1" } : response === "wrong" ? { sessionId: "2" } : {}),
    });
    await pollStatus();
    await flush();
    assert.deepEqual(observed, response === "matched" ? ["desktop"] : []);
    await native.closeNative();
  });
}

test("desktop whole episode Next honours the exact label without opening a torrent or recording the omitted episode", async t => {
  const f = await setup("#/watch/series/tt9");
  const { activeProfile } = await import("./profiles.ts");
  f.profile = activeProfile();
  t.after(() => {
    for (const key of localStorage.values.keys()) if (key.startsWith("vortx.web.episode-choices.")) localStorage.removeItem(key);
  });
  await open("#/watch/series/tt9");
  await press('[data-action="episode-options"]');
  await press('[data-action="mark-episode"][data-video-id="tt9:1:2"][data-kind="filler"]');
  await press('[data-action="skip-fillers"]');
  await press('[data-action="episode-options"]');
  assert.deepEqual(f.requests, []);
  await open();
  await press();
  assert.equal(f.creates.length, 1);
  await finish(); await complete();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:3"]);
  assert.equal(f.recorded.includes("tt9:1:2"), false);
  assert.equal(f.creates.length, 1);
  assert.deepEqual(f.starts, [75]);
  assert.ok(f.detail.querySelector('[data-action="play-stream"]'));
});

test("personal scenes send only bounded ranges to the negotiated native file and clear on profile change", async () => {
  const ui = await nativeReplayFixture(["mpv_set_scene_ranges", "mpv_step_frame"]);
  await ui.open();
  const get = key => ui.f.player.querySelector('[data-scene="' + key + '"]');
  assert.ok(get("tools") && !get("tools").closest("[hidden]"));
  get("tools").click();
  get("start").value = "25"; get("end").value = "31.25"; get("mute").click();
  await flush();
  assert.equal(ui.actions.length, 1);
  const [name, args] = ui.actions[0];
  assert.equal(name, "mpv_set_scene_ranges"); assert.equal(args.sessionId, "1");
  assert.deepEqual(args.ranges, [{ startMs: 25000, endMs: 31250, kind: "mute" }]);
  assert.equal(args.durationMs, 1800000);
  assert.ok(!get("words"));
  leaveAndReturn();
  await flush();
  assert.deepEqual(ui.actions.at(-1)[1].ranges, []);
  assert.ok(ui.actions.at(-1)[1].revision > args.revision);
});

test("personal scene native D-pad can edit a field and a late position cannot overwrite typed input", async () => {
  const ui = await nativeReplayFixture(["mpv_set_scene_ranges", "mpv_step_frame"]);
  await ui.open();
  const get = key => ui.f.player.querySelector('[data-scene="' + key + '"]');
  get("tools").click();
  get("start").focus(); get("start").dispatchEvent(keydown("ArrowDown"));
  assert.equal(document.activeElement, get("start-now"));
  const waiting = later();
  ui.state.sample = waiting.promise;
  get("start-now").click();
  get("start").value = "5";
  get("start").dispatchEvent(new FakeEvent("input", { bubbles: true }));
  waiting.release({ positionMs: 20111, durationMs: 1800000, paused: false });
  await flush();
  assert.equal(get("start").value, "5");
});

test("native drawer episode finder keeps the true Next seat, remote sort and private shuffle use the right episode", async () => {
  const f = await setup("#/detail/series/tt9");
  f.metadata = { id: "tt9", type: "series", name: "Show", videos: [
    { id: "tt9:1:1", season: 1, episode: 1, released: "2020-01-03" },
    { id: "tt9:1:2", season: 1, episode: 2, released: "2020-01-01", title: "Secret" },
    { id: "tt9:1:3", season: 1, episode: 3, released: "2999-04-01" },
    { id: "tt9:2:1", season: 2, episode: 1, released: "2020-01-02" },
  ] };
  await open();
  await press();
  const find = selector => f.player.querySelector(selector);
  const shuffle = key => find('[data-shuffle="' + key + '"]');
  find("#pl-browse").click();
  assert.match(document.activeElement.textContent, /S1 E2/);
  const pad = native.nativeGamepadTarget();
  pad({ action: "moveUp" });
  assert.equal(document.activeElement, find(".episode-query"));
  pad({ action: "moveUp" });
  assert.ok(document.activeElement.hasAttribute("data-episode-order"));
  find('[data-episode-order="newest"]').click();
  assert.match(find(".pb-episode").textContent, /S1 E3/);
  find('[data-episode-order="oldest"]').click();
  assert.match(find(".pb-episode").textContent, /S1 E2/);
  assert.ok(find(".pb-episode").querySelector(".pb-concealed"));
  assert.doesNotMatch(f.player.textContent, /Secret/);
  shuffle("toggle").click();
  assert.match(shuffle("open").textContent, /S1 E2/);
  shuffle("private").click();
  assert.deepEqual(f.requests, ["tt9:1:1"]);
  assert.equal(f.starts.length, 1);
  f.rows = async () => rows(direct);
  shuffle("open").click();
  await flush();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
  assert.equal(desktop.nativePlaybackOwned(), false);
  assert.equal(f.web.length, 0);
  assert.equal(f.detail.querySelector('[data-action="private-playback"]').getAttribute("aria-pressed"), "true");
  await press();
  assert.equal(f.web[0].options.privatePlayback, true);
  assert.equal(f.web[0].options.browse, undefined);
  assert.equal(f.web[0].options.onNextEpisode, undefined);
  assert.equal(f.starts.length, 1);
});

test("series shuffle in the desktop drawer preserves source choice and cancellation on the normal play path", async () => {
  const f = await setup();
  await press();
  const lookup = later();
  f.rows = () => lookup.promise;
  f.player.querySelector("#pl-browse").click();
  const shuffle = key => f.player.querySelector('[data-shuffle="' + key + '"]');
  assert.ok(shuffle("toggle"));
  shuffle("toggle").click();
  const first = shuffle("open").textContent;
  shuffle("again").click();
  const openPick = shuffle("open");
  assert.notEqual(openPick.textContent, first);
  const code = openPick.textContent.match(/S1 E([23])/);
  assert.ok(code);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
  openPick.click(); openPick.click();
  await flush();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:" + code[1]]);
  await native.closeNative();
  lookup.release(rows());
  await flush();
  assert.equal(f.starts.length, 1);
  assert.equal(f.web.length, 0);
});

test("series shuffle remote Back collapses the options while the drawer Close button returns directly to the player", async () => {
  const f = await setup();
  await press();
  const find = selector => f.player.querySelector(selector);
  const toggle = () => find('[data-shuffle="toggle"]');
  find("#pl-browse").click();
  toggle().click();
  const pad = native.nativeGamepadTarget();
  assert.equal(native.dismissNativeBrowser(), true);
  assert.equal(document.activeElement, toggle());
  assert.equal(toggle().getAttribute("aria-expanded"), "false");
  pad({ action: "moveUp" });
  assert.ok(document.activeElement.classList.contains("pb-close"));
  toggle().click();
  find(".pb-close").onclick();
  assert.equal(find(".pb-overlay"), null);
  assert.equal(document.activeElement, find("#pl-browse"));
  assert.deepEqual(f.requests, ["tt9:1:1"]);
});

test("Up next desktop source choice confirms one destination and never creates the next torrent", async () => {
  const f = await setup();
  await press();
  f.progress({ payload: { sessionId: "1", positionMs: 97000, durationMs: 100000 } });
  const choose = f.player.querySelector("#up-next-source");
  choose.focus();
  assert.equal(f.player.querySelector("#up-next").hidden, false);
  assert.doesNotMatch(f.player.innerHTML, /Part 2/);
  assert.deepEqual(f.requests, ["tt9:1:1"]);
  choose.click();
  await flush();
  choose.click();
  assert.deepEqual(f.requests, ["tt9:1:1", "tt9:1:2"]);
  assert.equal(f.creates.length, 1);
  assert.equal(f.starts.length, 1);
  assert.equal(desktop.nativePlaybackOwned(), false);
  assert.equal(document.activeElement, f.detail.querySelector('[data-action="play-stream"]'));
  await press('[data-action="play-stream"]');
  assert.deepEqual(f.starts, [75, 75]);
  assert.equal(f.creates.length, 2);
});

test("native tracks use actual per-kind IDs, confirm choices, and retire stale or replaced menus", async () => {
  const f = await setup("#/watch/movie/tt5");
  f.trackSettings = { audioLang: "pt-BR", subtitleLang: "zh-Hant", subtitlesMode: "always" };
  const invoke = globalThis.__TAURI__.core.invoke;
  const changes = [];
  const track = (kind, id, language, selected = false) => ({
    kind, id, language, selected, forced: false, sdh: false, original: false, commentary: false, descriptive: false, default: false,
  });
  let rows = [track("audio", 37, "pt-PT", true), track("audio", 91, "pob"),
    { ...track("audio", 99, "pt-BR"), commentary: true },
    track("sub", 91, "zh-Hans"), track("sub", 123, "chi-Hant-TW")];
  globalThis.__TAURI__.core.invoke = async (name, args) => {
    if (name === "mpv_tracks" || name === "mpv_choose_track") {
      assert.equal(args.sessionId, "1");
      if (name === "mpv_choose_track") {
        assert.deepEqual(args.expected, rows);
        changes.push([args.kind, args.id]);
        rows = rows.map(row => row.kind === args.kind ? { ...row, selected: row.id === args.id } : row);
      }
      return structuredClone(rows);
    }
    const reply = await invoke(name, args);
    if (name === "server_base_url") reply.methods.push("mpv_tracks", "mpv_choose_track");
    return reply;
  };
  try {
    assert.ok(await desktop.primeTorrentServer());
    await press();
    await flush();
    assert.deepEqual(changes, [["audio", 91], ["sub", 123]]);
    f.player.querySelector("[data-player-more]").click();
    await flush();
    const button = key => f.player.querySelector('[data-native-track="' + key + '"]');
    assert.equal(button("audio:91").getAttribute("aria-checked"), "true");
    assert.equal(button("sub:123").getAttribute("aria-checked"), "true");
    const comment = button("audio:99");
    comment.focus();
    comment.click();
    await flush();
    assert.deepEqual(changes.at(-1), ["audio", 99]);
    assert.equal(document.activeElement, button("audio:99"));
    button("sub:0").click();
    await flush();
    assert.deepEqual(changes.at(-1), ["sub", 0]);
    const old = button("sub:91");
    rows = [track("audio", 99, "it", true), track("sub", 91, "en")];
    await pollStatus();
    old.click();
    await flush();
    assert.equal(changes.length, 4);
    f.account++;
    button("sub:91")?.click();
    await flush();
    assert.equal(changes.length, 4);
  } finally { delete f.trackSettings; }
});

test("native tracks explain a legacy shell without sending unsupported commands", async () => {
  const f = await setup("#/watch/movie/tt5", true);
  await press();
  f.player.querySelector("[data-player-more]").click();
  await flush();
  assert.match(f.player.querySelector(".pa-native").textContent, /audio and subtitles.*native player/i);
  assert.equal(f.commands.some(name => name.startsWith("mpv_track") || name === "mpv_choose_track"), false);
});

test("an unconfirmed automatic switch does not loop, and a changed native inventory can recover", async () => {
  const f = await setup("#/watch/movie/tt5");
  f.trackSettings = { audioLang: "en-GB", subtitlesMode: "off" };
  const invoke = globalThis.__TAURI__.core.invoke;
  const changes = [];
  const row = (id, language, selected) => ({
    kind: "audio", id, language, selected, forced: false, sdh: false, original: false,
    commentary: false, descriptive: false, default: false,
  });
  let rows = [row(9, "fr", true), row(13, "en-GB", false)];
  globalThis.__TAURI__.core.invoke = async (name, args) => {
    if (name === "mpv_choose_track") {
      changes.push(args.id);
      if (args.id === 14) rows = [row(9, "fr", false), row(14, "en-GB", true)];
      return structuredClone(rows);
    }
    if (name === "mpv_tracks") return structuredClone(rows);
    const reply = await invoke(name, args);
    if (name === "server_base_url") reply.methods.push("mpv_tracks", "mpv_choose_track");
    return reply;
  };
  try {
    assert.ok(await desktop.primeTorrentServer());
    await press();
    await pollStatus();
    await pollStatus();
    assert.deepEqual(changes, [13]);
    f.player.querySelector("[data-player-more]").click();
    await flush();
    assert.match(f.player.querySelector(".pa-native").textContent, /could not switch/i);
    assert.equal(f.player.querySelector('[data-native-track="audio:9"]').getAttribute("aria-checked"), "true");
    rows = [row(9, "fr", true), row(14, "en-GB", false)];
    await pollStatus();
    assert.deepEqual(changes, [13, 14]);
    assert.equal(f.player.querySelector('[data-native-track="audio:14"]').getAttribute("aria-checked"), "true");
  } finally { delete f.trackSettings; }
});

test("desktop meters reuse foreground status, show measured cache flow and restart on output change", async () => {
  const f = await setup();
  await press();
  const original = performance;
  let wall = 10000;
  globalThis.performance = {now: () => wall};
  const requests = [];
  const sample = {
    "demuxer-cache-state": { start:10, end:48.5, "raw-input-rate":1250000, "fw-bytes":2000000, url:"private" },
    "demuxer-cache-duration":23.5, "current-vo":"gpu", "current-ao":"coreaudio",
    "estimated-vf-fps":24, "avsync":-0.012, "vo-delayed-frame-count":3,
    "mistimed-frame-count":5, "frame-drop-count":30,
  };
  f.readStatus = args => {
    requests.push(args);
    return {state:"playing",sessionId:"1",details:sample};
  };
  try {
    await pollStatus();
    assert.equal(requests.at(-1)?.meters, undefined);
    f.player.onclick({target:f.player.querySelector('[data-native-action="info"]')});
    await flush();
    assert.equal(requests.at(-1)?.meters, true);
    const panel = f.player.querySelector(".pl-info");
    assert.match(panel.textContent, /Cached range10 to 48\.5 s/);
    assert.match(panel.textContent, /Player input10.00 Mb\/s/);
    assert.match(panel.textContent, /Forward cache2.00 MB/);
    assert.match(panel.textContent, /A\/V offset-12 ms/);
    assert.match(panel.textContent, /Delayed frames3/);
    assert.match(panel.textContent, /Mistimed frames5/);
    assert.match(panel.textContent, /Estimated filter rate24 fps/);
    assert.doesNotMatch(panel.textContent, /private|p95|internet/i);
    wall += 2000;
    sample["frame-drop-count"]++;
    sample["demuxer-cache-duration"] = 18.5;
    await pollStatus();
    assert.match(panel.textContent, /Output drops1(?!\d)/);
    assert.match(panel.textContent, /Buffer low.*high18.5 .*23.5 s/);
    sample["current-ao"] = "alsa";
    sample["demuxer-cache-state"] = {start:88, end:22, "raw-input-rate":-1, "fw-bytes":"secret"};
    sample["avsync"] = Infinity;
    wall += 2000;
    await pollStatus();
    assert.doesNotMatch(panel.textContent, /Output drops|Buffer low|Cached range|Player input|offset|secret/);
    native.dismissNativeBrowser();
    await pollStatus();
    assert.equal(requests.at(-1)?.meters, undefined);
  } finally { globalThis.performance = original; }
});

test("a finite live window cannot consume a saved resume or write desktop progress and completion", async () => {
  const f = await setup("#/watch/movie/tt5");
  await native.playNative(torrent, "Scheduled", { live: true,
    item: { id: "tt5", type: "movie", name: "Scheduled", resumeId: "tt5" } });
  await flush();
  for (const seconds of [10, 99]) f.progress({ payload: { sessionId: "1", positionMs: seconds * 1000, durationMs: 100000 } });
  f.readStatus = () => eof();
  await pollStatus();
  assert.deepEqual(f.recorded, []);
  assert.equal(f.movieEnds, 0);
  assert.deepEqual(f.starts, [null]);
});

async function desktopRewind(t, { tracks = true, position = true } = {}) {
  const f = await setup("#/watch/movie/tt5");
  const invoke = globalThis.__TAURI__.core.invoke;
  const { viewerLocal } = await import("./viewerLocal.ts");
  const key = viewerLocal("track-preferences").key;
  const old = localStorage.getItem(key);
  localStorage.removeItem(key);
  f.trackSettings = { subtitlesMode: "off", subtitleLang: "fr", subtitleFallbackLang: "en" };
  t.after(() => {
    delete f.trackSettings;
    if (old !== null) localStorage.setItem(key, old);
    else localStorage.removeItem(key);
  });
  const row = (id, language) => ({ kind: "sub", id, language, selected: false, default: false, forced: false,
    commentary: false, descriptive: false, original: false, sdh: false });
  const state = { rows: [row(6, "en"), row(9, "fr")], picks: [], landed: true, positionMs: 65000,
    durationMs: 1800000, paused: false, delayedPick: null, lostPick: false };
  globalThis.__TAURI__.core.invoke = async (name, args) => {
    const reply = await invoke(name, args);
    if (name === "server_base_url") {
      if (tracks) reply.methods.push("mpv_tracks", "mpv_choose_track");
      if (position) reply.methods.push("mpv_replay_position", "mpv_step_frame", "mpv_set_replay_range");
    }
    if (name === "mpv_seek_relative" && state.landed) state.positionMs = Math.max(0, state.positionMs + args.seconds * 1000);
    if (name === "mpv_seek_relative" && state.delayedSeek) await state.delayedSeek.promise;
    if (name === "mpv_replay_position") {
      assert.equal(args.sessionId, "1");
      if (state.delayedPosition) await state.delayedPosition.promise;
      return { positionMs: state.positionMs, durationMs: state.durationMs, paused: state.paused };
    }
    if (name === "mpv_tracks" || name === "mpv_choose_track") {
      assert.equal(args.sessionId, "1");
      if (name === "mpv_choose_track") {
        assert.deepEqual(args.expected, state.rows);
        state.picks.push(args.id);
        state.rows = state.rows.map(row => ({ ...row, selected: row.id === args.id }));
        if (state.delayedPick && args.id) await state.delayedPick.promise;
        if (state.lostPick && args.id) throw Error("lost reply");
      }
      return structuredClone(state.rows);
    }
    return reply;
  };
  assert.ok(await desktop.primeTorrentServer());
  await press();
  await flush();
  const find = selector => f.player.querySelector(selector);
  const toggle = () => find('[data-replay="rewind"]');
  const open = async () => {
    if (find(".pa-native").hidden) find("[data-player-more]").click();
    await flush();
    const tools = find('[data-replay="tools"]');
    if (tools && tools.getAttribute("aria-expanded") === "false") tools.click();
  };
  const enable = async () => {
    await open();
    assert.ok(toggle() && !toggle().closest("[hidden]"), "embedded subtitle controls and exact position are available");
    assert.equal(toggle().getAttribute("aria-checked"), "true", "enabled on a new profile");
    toggle().click();
    await flush();
    assert.equal(toggle().getAttribute("aria-checked"), "false");
    toggle().click();
    await flush();
    assert.equal(toggle().getAttribute("aria-checked"), "true");
  };
  const seek = async (action = "back10") => {
    if (!find(".pa-native").hidden) native.dismissNativeBrowser();
    f.player.onclick({ target: find('[data-native-action="' + action + '"]') });
    await flush();
  };
  const select = async id => {
    await open();
    find('[data-native-track="sub:' + id + '"]').click();
    await flush();
  };
  return { f, state, enable, open, toggle, seek, select };
}

test("desktop rewind captions need negotiated tracks and an exact replay position", async t => {
  const ui = await desktopRewind(t, { tracks: false });
  await ui.open();
  assert.ok(!ui.toggle() || ui.toggle().closest("[hidden]"));
});

test("desktop rewind captions retire a missing seek acknowledgement without blocking the next gesture", async t => {
  const ui = await desktopRewind(t);
  await ui.enable();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const lost = ui.state.delayedSeek = later();
  await ui.seek();
  t.mock.timers.tick(15000);
  await flush();
  assert.deepEqual(ui.state.picks, []);
  ui.state.delayedSeek = null;
  await ui.seek();
  const landed = ui.state.positionMs;
  lost.release();
  await flush();
  assert.equal(landed, 45000);
  assert.deepEqual(ui.state.picks, [9]);
});

test("desktop rewind captions must not seek a new viewer while awaiting the original position", async t => {
  const ui = await desktopRewind(t);
  await ui.enable();
  ui.state.delayedPosition = later();
  await ui.seek();
  leaveAndReturn();
  ui.state.delayedPosition.release();
  await flush();
  assert.equal(ui.state.positionMs, 65000);
  assert.deepEqual(ui.state.picks, []);
});

test("desktop rewind captions retain one expiry during a delayed track change and two quick rewinds", async t => {
  const ui = await desktopRewind(t);
  await ui.enable();
  ui.state.delayedPick = later();
  await ui.seek();
  await ui.seek();
  assert.equal(ui.state.positionMs, 45000);
  ui.state.delayedPick.release();
  await flush();
  ui.state.positionMs = 56000;
  await pollStatus();
  assert.deepEqual(ui.state.picks, [9]);
  ui.state.positionMs = 65000;
  await pollStatus();
  assert.deepEqual(ui.state.picks, [9, 0]);
});

test("desktop rewind captions preserve both rapid transport commands when the first sample is pending", async t => {
  const ui = await desktopRewind(t);
  await ui.enable();
  ui.state.delayedPosition = later();
  await ui.seek();
  await ui.seek();
  ui.state.delayedPosition.release();
  await flush();
  assert.equal(ui.state.positionMs, 45000);
  assert.deepEqual(ui.state.picks, [9]);
});

test("desktop rewind captions recover even when the shell applies a pick without replying", async t => {
  const ui = await desktopRewind(t);
  await ui.enable();
  t.mock.timers.enable({ apis: ["setTimeout"] });
  ui.state.delayedPick = later();
  await ui.seek();
  assert.deepEqual(ui.state.picks, [9]);
  t.mock.timers.tick(5500);
  await flush();
  ui.state.positionMs = 65000;
  await pollStatus();
  assert.deepEqual(ui.state.picks, [9, 0]);
  ui.state.delayedPick.release();
  await flush();
  assert.deepEqual(ui.state.picks, [9, 0]);
});

test("desktop rewind captions borrow after the actual move, keep the last track and release at media time", async t => {
  const ui = await desktopRewind(t);
  const { state } = ui;
  await ui.open();
  assert.equal(ui.toggle().getAttribute("aria-checked"), "true");
  ui.toggle().click();
  await flush();
  await ui.seek();
  assert.deepEqual(state.picks, [], "an explicit opt-out survives a rewind");
  await ui.open();
  assert.equal(ui.toggle().getAttribute("aria-checked"), "false");
  ui.toggle().click();
  await flush();
  await ui.select(6); await ui.select(0);
  state.landed = false;
  await ui.seek();
  assert.deepEqual(state.picks, [6, 0]);
  state.landed = true;
  await ui.seek();
  assert.deepEqual(state.picks, [6, 0, 6]);
  await ui.seek();
  state.paused = true; state.positionMs = 54000;
  await pollStatus();
  assert.deepEqual(state.picks, [6, 0, 6]);
  state.paused = false; state.positionMs = 55000;
  await pollStatus();
  assert.deepEqual(state.picks, [6, 0, 6, 0]);
  await ui.seek();
  await ui.select(6);
  state.positionMs = 60000;
  await pollStatus();
  assert.equal(state.rows[0].selected, true, "an explicit pick of the same track survives");
  await ui.seek();
  assert.equal(state.rows[0].selected, true);
});

test("desktop rewind captions ignore replaced inventory, forward jumps and stale ownership", async t => {
  const ui = await desktopRewind(t);
  const { state } = ui;
  await ui.enable();
  await ui.seek();
  assert.deepEqual(state.picks, [9]);
  await ui.seek("fwd10");
  assert.deepEqual(state.picks, [9, 0]);
  await ui.seek();
  state.rows[1].language = "de";
  await pollStatus();
  state.positionMs = 66000;
  await pollStatus();
  assert.deepEqual(state.picks, [9, 0, 9], "a different track using the same id must not be switched off");
  leaveAndReturn();
  await ui.seek();
  assert.deepEqual(state.picks, [9, 0, 9]);
});

for (const failure of ["lost", "retired"]) test("desktop rewind captions reconcile a " + failure + " selection reply", async t => {
  const ui = await desktopRewind(t);
  const { state } = ui;
  await ui.enable();
  if (failure === "lost") state.lostPick = true;
  else state.delayedPick = later();
  await ui.seek();
  assert.equal(state.picks[0], 9);
  if (state.delayedPick) {
    leaveAndReturn();
    state.delayedPick.release();
    await flush();
  } else {
    state.positionMs = 66000;
    await pollStatus();
  }
  assert.deepEqual(state.picks, [9, 0], "only the confirmed temporary selection is released");
});

test("desktop rewind captions follow an updated inventory while the same menu stays open", async t => {
  const ui = await desktopRewind(t);
  await ui.open();
  assert.ok(ui.toggle() && !ui.toggle().closest("[hidden]"));
  ui.toggle().focus();
  const rows = ui.state.rows;
  ui.state.rows = [];
  await pollStatus();
  assert.ok(ui.toggle().closest("[hidden]"));
  assert.equal(document.activeElement.dataset.replay, "tools");
  ui.state.rows = rows;
  await pollStatus();
  assert.ok(!ui.toggle().closest("[hidden]"));
});

test("desktop rewind captions cancel a queued step after a newer forward command", async t => {
  const ui = await desktopRewind(t);
  await ui.enable();
  ui.state.delayedPosition = later();
  await ui.seek();
  await ui.seek();
  await ui.seek("fwd10");
  ui.state.delayedPosition.release();
  await flush();
  assert.equal(ui.state.positionMs, 75000);
  assert.deepEqual(ui.state.picks, []);
});

const intro = { type: "intro", start_ms: 30000, end_ms: 60000 };
async function nativeIntroFixture(t, {
  offset = 0, positionMs = 30000, segments = [intro], duration = 1800000, pending, supported = true, permission = true, kids = false, movie = false,
} = {}) {
  const f = await setup();
  closeDetail();
  const source = { ...torrent };
  f.rows = async () => rows(source);
  f.profile.kids = kids;
  f.skipAllowed = permission;
  t.after(() => { delete f.skipAllowed; });
  if (movie) f.manifest = async data => Response.json({ ...data, files: data.files.map((file, i) =>
    ({ ...file, name: "Film.mkv", path: i + "/Film.mkv" })) });
  location.hash = movie ? "#/watch/movie/tt0001234" : "#/watch/series/tt0001234?s=1&e=1";
  await openDetail(f.detail, f.providers, movie ? "movie" : "series", "tt0001234");
  await flush();
  const { viewerLocal } = await import("./viewerLocal.ts");
  const { updateSettings } = await import("./settings.ts");
  const key = viewerLocal("auto-skip-kinds").key;
  const setOffset = seconds => localStorage.setItem(key, JSON.stringify({ introPromptSeconds: seconds }));
  setOffset(offset);
  const style = document.documentElement.style;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  updateSettings({ onlineSkipSuggestions: permission, autoSkipDelaySeconds: 5 });
  t.after(() => {
    updateSettings({ onlineSkipSuggestions: false });
    document.documentElement.style = style;
    localStorage.removeItem(key);
    localStorage.removeItem(viewerLocal("title-skips").key);
  });
  const invoke = globalThis.__TAURI__.core.invoke, local = globalThis.fetch;
  const state = { positionMs, durationMs: 1800000, paused: false };
  const requests = [], seeks = [], measurements = [];
  globalThis.fetch = async (url, init) => {
    if (String(url).startsWith("http://127.0.0.1:")) return local(url, init);
    requests.push({ url, init });
    if (pending) await pending.promise;
    return Response.json({ duration_ms: duration, segments });
  };
  globalThis.__TAURI__.core.invoke = async (name, args) => {
    const reply = await invoke(name, args);
    if (name === "server_base_url" && supported) reply.methods.push("mpv_replay_position", "mpv_step_frame");
    if (name === "mpv_replay_position") {
      measurements.push(args.sessionId);
      return state.read ? state.read.promise : { ...state };
    }
    if (name === "mpv_seek_relative") {
      seeks.push(args.seconds);
      if (state.reject) throw Error("seek failed");
      state.positionMs += args.seconds * 1000;
    }
    return reply;
  };
  assert.ok(await desktop.primeTorrentServer());
  await press();
  await flush();
  assert.deepEqual(f.starts, [75]);
  const find = action => f.player.querySelector('[data-native-action="' + action + '"]');
  const button = () => find("skip-intro");
  const shown = () => !!button() && !button().hidden;
  const progress = async ms => {
    state.positionMs = ms;
    f.progress({ payload: { sessionId: "1", positionMs: ms, durationMs: state.durationMs } });
    await flush();
  };
  return { f, state, requests, seeks, measurements, button, shown, progress, find, setOffset, source, updateSettings };
}

test("desktop Intro lead respects prior cues and stories, then remeasures exactly once on S", async t => {
  const ui = await nativeIntroFixture(t, { offset: -10, positionMs: 21000,
    segments: [intro, { type: "recap", start_ms: 0, end_ms: 23500 }, { type: "post_credit", start_ms: 24000, end_ms: 26000 }] });
  assert.equal(ui.requests.length, 1);
  assert.equal(ui.requests[0].url, "https://skip.vortx.tv/skip?key=imdb%3Att0001234%3A1%3A1");
  assert.equal(ui.requests[0].init.credentials, "omit");
  assert.equal(ui.shown(), false);
  await ui.progress(23300);
  await ui.progress(25999);
  assert.equal(ui.shown(), false);
  await ui.progress(26000);
  assert.equal(ui.shown(), true);
  assert.equal(ui.button().getAttribute("aria-keyshortcuts"), "S");
  assert.equal(ui.button().textContent, "Skip Intro");
  const pressS = options => document.body.dispatchEvent(keydown("s", options));
  pressS({ ctrlKey: true });
  pressS({ repeat: true });
  pressS({ isComposing: true });
  ui.find("pause").dispatchEvent(keydown("s"));
  assert.deepEqual(ui.seeks, []);
  const before = ui.measurements.length;
  ui.state.positionMs = 27825;
  assert.equal(pressS(), false);
  pressS({ repeat: true });
  pressS();
  await flush();
  assert.deepEqual(ui.seeks, [32.175]);
  assert.equal(ui.shown(), false);
  assert.ok(ui.measurements.length >= before + 1);
  assert.ok(ui.measurements.every(id => id === "1"));
});

test("desktop Intro clamps delay, keeps the half-second end guard and restores controller focus", async t => {
  const ui = await nativeIntroFixture(t, { offset: 10, segments: [{ ...intro, end_ms: 36000 }] });
  assert.equal(ui.shown(), false);
  await ui.progress(34499);
  assert.equal(ui.shown(), false);
  await ui.progress(34500);
  assert.equal(ui.shown(), true);
  const pad = native.nativeGamepadTarget();
  ui.find("pause").focus();
  assert.ok(pad({ action: "moveUp" }));
  assert.equal(document.activeElement, ui.button());
  await ui.progress(35500);
  assert.equal(ui.shown(), false);
  assert.equal(document.activeElement, ui.find("pause"));
  await ui.progress(35000);
  pad({ action: "moveUp" });
  pad({ action: "select" });
  await flush();
  assert.deepEqual(ui.seeks, [1]);
});

test("desktop Intro never jumps from a stale position, manual seek, or changed prompt offset", async t => {
  const ui = await nativeIntroFixture(t);
  assert.equal(ui.shown(), true);
  ui.state.positionMs = 59999;
  ui.button().click();
  await flush();
  assert.deepEqual(ui.seeks, []);
  assert.equal(ui.shown(), false);
  await ui.progress(30000);
  ui.setOffset(10);
  ui.button().click();
  await flush();
  assert.deepEqual(ui.seeks, []);
  await ui.progress(41000);
  assert.equal(ui.shown(), true);
  const wait = ui.state.read = later();
  ui.button().click();
  await flush();
  delete ui.state.read;
  ui.f.player.onclick({ target: ui.find("fwd10") });
  assert.equal(ui.shown(), false);
  wait.release({ ...ui.state, positionMs: 41000 });
  await flush();
  assert.deepEqual(ui.seeks, [10]);
});

test("desktop Intro is always manual, honours Never, and retires the cue on consent withdrawal", async t => {
  const ui = await nativeIntroFixture(t);
  const choice = name => ui.f.player.querySelector('[data-title-skip="' + name + '"]');
  assert.equal(ui.shown(), true);
  ui.f.player.querySelector("[data-player-more]").click();
  choice("open").click();
  assert.match(choice("intro-note").textContent, /manual only/i);
  choice("intro").click();
  choice("intro-never").click();
  await ui.progress(45000);
  assert.equal(ui.shown(), false);
  choice("reset").click();
  native.dismissNativeBrowser();
  native.dismissNativeBrowser();
  await ui.progress(49000);
  assert.equal(ui.shown(), true);
  ui.updateSettings({ onlineSkipSuggestions: false });
  ui.updateSettings({ onlineSkipSuggestions: true });
  assert.equal(ui.shown(), false);
  assert.deepEqual(ui.seeks, []);
  assert.equal(ui.requests.length, 1);
});

for (const reason of ["profile", "file", "account", "replacement", "hidden", "repeat", "duration"]) {
  test("desktop Intro drops a pending press after a change of " + reason, async t => {
    const ui = await nativeIntroFixture(t);
    assert.equal(ui.shown(), true);
    const read = ui.state.read = later();
    ui.button().click();
    await flush();
    if (reason === "profile") leaveAndReturn();
    if (reason === "file") ui.source.fileIdx = 0;
    if (reason === "account") ui.f.account++;
    if (reason === "replacement") await native.playNative(torrent, "New file");
    if (reason === "hidden") {
      document.hidden = true;
      document.dispatchEvent(new FakeEvent("visibilitychange"));
      document.hidden = false;
    }
    const range = reason === "repeat" ? { startMs: 30000, endMs: 40000 } : {};
    read.release({ positionMs: 30500, durationMs: reason === "duration" ? 1801000 : 1800000, paused: false, ...range });
    await flush();
    assert.deepEqual(ui.seeks, []);
  });
}

test("desktop Intro cancels an unfinished request on close and ignores the late timeline", async t => {
  const pending = later();
  const ui = await nativeIntroFixture(t, { pending });
  await ui.progress(34000);
  assert.equal(ui.shown(), false);
  assert.equal(ui.requests.length, 1);
  await native.closeNative();
  assert.equal(ui.requests[0].init.signal.aborted, true);
  pending.release();
  await flush();
  assert.equal(ui.shown(), false);
  assert.deepEqual(ui.seeks, []);
});

for (const [reason, options, calls] of [
  ["legacy position", { supported: false }, 0], ["consent", { permission: false }, 0], ["children", { kids: true }, 0],
  ["other edition", { duration: 1803000 }, 1], ["overlap", { segments: [intro, { type: "recap", start_ms: 0, end_ms: 35000 }] }, 1],
  ["protected story", { segments: [intro, { type: "post_credit", start_ms: 29000, end_ms: 40000 }] }, 1],
]) test("desktop Intro withholds the action for " + reason, async t => {
  const ui = await nativeIntroFixture(t, options);
  await ui.progress(42000);
  assert.equal(ui.requests.length, calls);
  assert.equal(ui.shown(), false);
  document.body.dispatchEvent(keydown("s"));
  await flush();
  assert.deepEqual(ui.seeks, []);
});

test("desktop Intro moves on verified boundaries between progress reports without taking focus back at the real start", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const ui = await nativeIntroFixture(t, { positionMs: 20500, offset: -9 });
  assert.equal(ui.shown(), false);
  ui.state.positionMs = 21000;
  t.mock.timers.tick(500);
  await flush();
  assert.equal(ui.shown(), true);
  ui.find("pause").focus();
  ui.find("pause").dispatchEvent(keydown("ArrowUp"));
  assert.equal(document.activeElement, ui.button());
  ui.state.positionMs = 30000;
  t.mock.timers.tick(9000);
  await flush();
  assert.equal(document.activeElement, ui.button());
  ui.state.positionMs = 59500;
  t.mock.timers.tick(29500);
  await flush();
  assert.equal(ui.shown(), false);
  assert.equal(document.activeElement, ui.find("pause"));
  assert.deepEqual(ui.seeks, []);
});

test("desktop Intro does not poll a stalled boundary or unrelated storage changes", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const ui = await nativeIntroFixture(t, { positionMs: 29900 });
  const count = ui.measurements.length;
  for (let i = 0; i < 10; i++) {
    t.mock.timers.tick(100);
    window.dispatchEvent(Object.assign(new Event("storage"), { key: "irrelevant" }));
    await flush();
  }
  assert.equal(ui.measurements.length, count + 1);
  assert.equal(ui.shown(), false);
  await ui.progress(30200);
  assert.equal(ui.shown(), true);
});

test("desktop Intro discards an older press when newer file progress passes its end", async t => {
  const ui = await nativeIntroFixture(t);
  const read = ui.state.read = later();
  ui.button().click();
  await flush();
  await ui.progress(62000);
  read.release({ positionMs: 32000, durationMs: 1800000, paused: false });
  await flush();
  assert.deepEqual(ui.seeks, []);
  assert.equal(ui.shown(), false);
});

test("desktop Intro fails closed on a lost position and reports a rejected seek without inventing progress", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const ui = await nativeIntroFixture(t);
  const read = ui.state.read = later();
  ui.button().click();
  await flush();
  t.mock.timers.tick(501);
  await flush();
  assert.deepEqual(ui.seeks, []);
  assert.equal(ui.shown(), false);
  const status = () => ui.f.player.querySelector(".native-intro [role=status]").textContent;
  assert.match(status(), /unavailable/i);
  delete ui.state.read;
  read.release({ ...ui.state });
  await ui.progress(31400);
  assert.equal(status(), "");
  ui.state.reject = true;
  ui.button().click();
  await flush();
  assert.match(status(), /could not skip/i);
  assert.equal(ui.state.positionMs, 31400);
  assert.deepEqual(ui.f.recorded, ["tt0001234:1:1"]);
  assert.equal(ui.shown(), true);
});

test("desktop Intro cancels the menu action when its menu is closed while checking", async t => {
  const ui = await nativeIntroFixture(t);
  ui.f.player.querySelector("[data-player-more]").click();
  await flush();
  const choice = id => ui.f.player.querySelector('[data-title-skip="' + id + '"]');
  choice("open").click();
  const read = ui.state.read = later();
  choice("now").click();
  await flush();
  native.dismissNativeBrowser();
  read.release({ positionMs: 32000, durationMs: 1800000, paused: false });
  await flush();
  assert.deepEqual(ui.seeks, []);
});

test("desktop Intro keeps focus on transport when consent is withdrawn", async t => {
  const ui = await nativeIntroFixture(t);
  ui.button().focus();
  ui.updateSettings({ onlineSkipSuggestions: false });
  assert.equal(document.activeElement, ui.find("pause"));
});

test("desktop Intro withholds a relative seek that would land at a protected scene", async t => {
  const ui = await nativeIntroFixture(t, { segments: [intro, { type: "post_credit", start_ms: 45150, end_ms: 57000 }] });
  assert.equal(ui.shown(), false);
  document.body.dispatchEvent(keydown("s"));
  await flush();
  assert.deepEqual(ui.seeks, []);
});

test("desktop Intro never transfers a pointer press between different admitted cues", async t => {
  const ui = await nativeIntroFixture(t, { segments: [intro, { ...intro, start_ms: 180000, end_ms: 210000 }] });
  const button = ui.button();
  button.dispatchEvent(new FakeEvent("pointerdown", { isPrimary: true, button: 0 }));
  await ui.progress(185000);
  button.dispatchEvent(new FakeEvent("click", { detail: 1 }));
  await flush();
  assert.deepEqual(ui.seeks, []);
  button.dispatchEvent(new FakeEvent("pointerdown", { isPrimary: true, button: 0 }));
  button.dispatchEvent(new FakeEvent("click", { detail: 1 }));
  await flush();
  assert.deepEqual(ui.seeks, [25]);
});

test("desktop Intro accepts an exact checked film and uses the title menu without an automatic seek", async t => {
  const ui = await nativeIntroFixture(t, { movie: true, offset: 5 });
  assert.equal(ui.requests[0].url, "https://skip.vortx.tv/skip?key=imdb%3Att0001234");
  assert.equal(ui.shown(), false);
  await ui.progress(35000);
  assert.equal(ui.shown(), true);
  ui.f.player.querySelector("[data-player-more]").click();
  await flush();
  const choice = id => ui.f.player.querySelector('[data-title-skip="' + id + '"]');
  choice("open").click();
  assert.deepEqual(ui.seeks, []);
  choice("now").click();
  await flush();
  assert.deepEqual(ui.seeks, [25]);
});

test("desktop Intro drops a pending boundary sample when a later report is beyond the last cue", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const ui = await nativeIntroFixture(t, { positionMs: 29500 });
  const read = ui.state.read = later();
  t.mock.timers.tick(500);
  await flush();
  await ui.progress(61500);
  read.release({ positionMs: 30000, durationMs: 1800000, paused: false });
  await flush();
  assert.equal(ui.shown(), false);
});

async function nativeIntroMenu(ui) {
  ui.f.player.querySelector("[data-player-more]").click();
  await flush();
  const open = ui.f.player.querySelector('[data-title-skip="open"]');
  open.click();
  const now = ui.f.player.querySelector('[data-title-skip="now"]');
  assert.equal(now.hidden, false);
  assert.equal(now.textContent, "Skip Intro now");
  return { now, open };
}

test("desktop Intro menu keeps a pointer on its original cue and opening", async t => {
  const ui = await nativeIntroFixture(t, { segments: [intro, { ...intro, start_ms: 180000, end_ms: 210000 }] });
  const { now, open } = await nativeIntroMenu(ui);
  const down = () => now.dispatchEvent(new FakeEvent("pointerdown", { bubbles: true, isPrimary: true, button: 0 }));
  const release = async () => {
    now.dispatchEvent(new FakeEvent("click", { bubbles: true, detail: 1 }));
    await flush();
  };
  down();
  await ui.progress(185000);
  await release();
  assert.deepEqual(ui.seeks, []);
  down();
  await ui.progress(31000);
  await ui.progress(186000);
  await release();
  assert.deepEqual(ui.seeks, []);
  down();
  native.dismissNativeBrowser();
  open.click();
  await release();
  assert.deepEqual(ui.seeks, []);
  down();
  now.dispatchEvent(new FakeEvent("pointercancel", { bubbles: true }));
  await release();
  assert.deepEqual(ui.seeks, []);
  down();
  await ui.progress(187000);
  await release();
  assert.deepEqual(ui.seeks, [23]);
});

for (const activation of ["keyboard", "assistive"]) {
  test("desktop Intro menu Back retires a pending " + activation + " action across reopening", async t => {
    const ui = await nativeIntroFixture(t);
    const { now, open } = await nativeIntroMenu(ui);
    const activate = () => {
      now.focus();
      if (activation === "keyboard") now.dispatchEvent(keydown("Enter"));
      else now.click();
    };
    const prior = ui.measurements.length;
    const stale = ui.state.read = later();
    activate();
    await flush();
    assert.equal(ui.measurements.length, prior + 1);
    assert.ok(native.dismissNativeBrowser());
    assert.equal(document.activeElement, open);
    open.click();
    stale.release({ positionMs: 32400, durationMs: 1800000, paused: false });
    await flush();
    assert.deepEqual(ui.seeks, []);
    delete ui.state.read;
    ui.state.positionMs = 35000;
    activate();
    await flush();
    assert.deepEqual(ui.seeks, [25]);
  });
}

test("desktop Intro menu lets a new opening act before the old position check resolves", async t => {
  const ui = await nativeIntroFixture(t);
  const { now, open } = await nativeIntroMenu(ui);
  const stale = ui.state.read = later();
  now.click();
  await flush();
  open.click();
  open.click();
  delete ui.state.read;
  ui.state.positionMs = 37000;
  now.click();
  await flush();
  assert.deepEqual(ui.seeks, [23]);
  stale.release({ positionMs: 31000, durationMs: 1800000, paused: false });
  await flush();
  assert.deepEqual(ui.seeks, [23]);
});

for (const mode of ["EOF","manual","checked path","unlabelled","direct"]) {
  test("a peer audio fallback cannot change the series language (" + mode + ")", async t => {
    const f = await setup("#/detail/series/tt9");
    const member = (n,lang,hash) => ({name:("4K " + lang).trim(),infoHash:hash.repeat(40),fileIdx:0,
      behaviorHints:{bingeGroup:"watched",filename:"Title.S01E0" + n + ".2160p.WEB-DL.x264-Crew.mkv"}});
    const first = member(1,"Japanese","a"), second = member(2,["unlabelled","checked path"].includes(mode) ? "" : "French","b");
    const other = member(3,"French","c"), right = member(3,"Japanese","d");
    if (mode === "direct") for (const entry of [other,right]) {
      entry.url = "https://media.invalid/" + entry.infoHash[0] + "/" + entry.behaviorHints.filename;
      delete entry.infoHash;
      delete entry.fileIdx;
    }
    f.rows = async id => id.endsWith(":1") ? rows(first) : id.endsWith(":2") ? rows(second) :
      [{...rows(right)[0],streams:[other,right]}];
    globalThis.fetch = async url => {
      f.creates.push(url);
      const entry = [first,second,other,right].find(row => row.infoHash && url.endsWith("/" + row.infoHash + "/create"));
      let name = entry.behaviorHints.filename;
      if (mode === "checked path" && entry === second) name = name.replace("x264","French.x264");
      const response = Response.json({infoHash:entry.infoHash,files:[{name,length:2345678901}]});
      Object.defineProperty(response,"url",{value:url});
      return response;
    };
    await open();
    await press();
    for (const sessionId of ["1","2"]) {
      for (const positionMs of [85000,90000,99000]) f.progress({payload:{sessionId,positionMs,durationMs:100000}});
      await flush();
      assert.equal(f.creates.length,Number(sessionId));
      if (mode === "manual") {
        if (sessionId === "2") {
          const later = Date.now()+1000;
          t.mock.method(Date,"now",() => later);
        }
        f.player.onclick({target:f.player.querySelector('[data-native-action="next"]')});
      }
      else { f.readStatus = () => eof(sessionId); await pollStatus(); }
      await flush(); await flush();
    }
    if (mode === "direct") assert.equal(f.web[0]?.url,right.url);
    else assert.equal(f.urls[2],"http://127.0.0.1:49152/" + right.infoHash + "/0");
  });
}
for (const mode of ["FA labelled", "FB no language", "My audio", "manual Next", "drawer jump", "same pack",
  "rotating hash", "rotating hash wrong team", "rotating hash wrong grade", "rotating hash wrong id",
  "FC cache", "FD direct", "FE direct unlabelled", "direct drawer", "direct My audio", "direct preferred",
  "direct unavailable", "direct wrong episode", "direct foreign", "direct lower", "direct private", "direct other group",
  "checked then direct", "checked then direct My audio", "checked then lower",
  "server CAM", "server WEBRip", "server hidden", "server AV1", "server French My audio",
  "earlier exact file", "wrong episode", "other group", "other provider", "no movement", "instant", "direct only",
  "new trackers", "foreign", "foreign My audio", "quality drop", "server episode", "server quality", "server language", "server series",
  "ambiguous file", "lost viewer", "retired session"]) {
  test("only a witnessed peer episode can open the next verified peer file (" + mode + ")", async () => {
    const f = await setup("#/detail/series/tt9");
    const target = mode === "drawer jump" || mode === "direct drawer" ? 3 : 2;
    const fileName = n => "Title.S01E0" + n + ".2160p.WEB-DL." +
      (["FA labelled", "FC cache", "FD direct"].includes(mode) ? "English." : "") + "x264-Crew.mkv";
    const peer = n => ({ name:"4K", infoHash:(n === 1 ? "c" : "d").repeat(40), fileIdx:0,
      behaviorHints:{ filename:fileName(n), bingeGroup:"watched" } });
    const first = peer(1), next = peer(target);
    if (mode.endsWith("My audio")) f.episodeSettings = { preferredAudioOnly:true };
    if (mode === "server hidden") f.episodeSettings = { hideWords:"unwanted" };
    if (mode === "server AV1") f.episodeSettings = { hideAV1:true };
    if (mode === "server French My audio") next.name += " English";
    if (mode === "same pack") { next.infoHash = first.infoHash; next.fileIdx = 1; }
    if (mode.startsWith("rotating hash")) {
      for (const item of [first,next]) item.behaviorHints.bingeGroup = "torrentio|" + item.infoHash;
      if (mode.endsWith("id")) next.behaviorHints.bingeGroup = "torrentio|" + "e".repeat(40);
      if (mode.endsWith("team")) next.behaviorHints.filename = fileName(target).replace("Crew","Other");
      if (mode.endsWith("grade")) next.behaviorHints.filename = fileName(target).replace("WEB-DL","BD.Remux");
    }
    if (mode === "earlier exact file") next.infoHash = first.infoHash;
    if (mode === "other group") next.behaviorHints.bingeGroup = "unrelated";
    if (mode === "new trackers") next.sources = ["tracker:https://new.invalid/announce"];
    if (mode.startsWith("foreign")) next.name += " Japanese";
    if (mode === "quality drop") next.behaviorHints.filename = fileName(target).replace("2160p", "720p");
    if (mode === "wrong episode") next.behaviorHints.filename = fileName(3);
    if (mode === "instant") next.url = "https://media.invalid/" + fileName(target);
    const direct = { name:"[RD+] 4K", url:"https://media.invalid/" + fileName(target),
      behaviorHints:{ filename:fileName(target), bingeGroup:"watched" } };
    if (mode === "FC cache") Object.assign(direct, { infoHash:next.infoHash, fileIdx:0 });
    if (mode === "direct unavailable") direct.name = "[RD download] 4K";
    if (mode === "direct wrong episode") direct.url = "https://media.invalid/" + fileName(3);
    if (mode === "direct foreign") direct.name += " French";
    if (mode === "direct lower") direct.name = "[RD+] 720p";
    if (mode === "direct private") direct.url = "http://127.0.0.1/" + fileName(target);
    if (mode === "direct other group") direct.behaviorHints.bingeGroup = "other";
    if (mode.startsWith("checked then")) {
      direct.name = mode === "checked then lower" ? "[RD+] 720p English" : "[RD+] 4K English";
      direct.url = direct.url.replace("-Crew","-Others");
      direct.behaviorHints.filename = direct.behaviorHints.filename.replace("-Crew","-Others");
    }
    const upgrade = ["FC cache","FD direct","FE direct unlabelled","direct drawer","direct My audio","direct preferred",
      "direct foreign","checked then direct","checked then direct My audio"].includes(mode);
    const offers = mode === "direct preferred" || mode.startsWith("checked then") ? [next, direct] :
      upgrade || (mode.startsWith("direct ") && mode !== "direct only") ? [direct] : [next];
    f.rows = async id => id.endsWith(":1") ? rows(first) :
      [{ ...rows(next)[0], streams:offers, transportUrl:mode === "other provider" ? "b" : "a" }];
    globalThis.fetch = async (url, init) => {
      const initial = !f.creates.length;
      f.creates.push(url);
      const hash = initial ? first.infoHash : next.infoHash;
      assert.equal(url, "http://127.0.0.1:49152/" + hash + "/create");
      assert.equal(init.redirect, "error");
      const title = n => {
        let name = fileName(n);
        if (n === target) {
          if (mode === "server episode") name = fileName(3);
          if (mode === "server quality") name = name.replace("2160p", "720p");
          if (mode === "server language" || mode.startsWith("checked then")) name = name.replace("x264", "French.x264");
          if (mode === "server French My audio") name = name.replace("x264","French.x264");
          if (mode === "server CAM") name = name.replace("WEB-DL","CAM.French");
          if (mode === "server WEBRip") name = name.replace("WEB-DL","WEBRip.French");
          if (mode === "server hidden") name = name.replace("x264","unwanted.x264");
          if (mode === "server AV1") name = name.replace("x264","AV1");
          if (mode === "server series") name = name.replace("Title", "Another");
          if (mode === "ambiguous file") name = "unidentified.mkv";
        }
        return { name, length:2345678901 };
      };
      const files = mode === "same pack" ? [title(1), title(target)] : [title(initial ? 1 : target)];
      if (!initial && mode === "lost viewer") f.account++;
      if (!initial && mode === "retired session") await native.closeNative();
      const response = new Response(JSON.stringify({ infoHash:hash, files }));
      Object.defineProperty(response, "url", { value:url });
      return response;
    };
    await open();
    await press();
    assert.deepEqual(f.urls, ["http://127.0.0.1:49152/" + first.infoHash + "/0"]);
    if (mode === "direct only") f.episodeSettings = { directLinksOnly:true };
    if (mode !== "no movement") {
      for (const positionMs of [85000, 90000, 99000]) f.progress({payload:{sessionId:"1", positionMs, durationMs:100000}});
    }
    await flush();
    assert.equal(f.creates.length, 1, "a clock tick never starts a peer job");
    if (mode === "drawer jump" || mode === "direct drawer") {
      f.player.querySelector("#pl-browse").click();
      const episode = [...f.player.querySelectorAll(".pb-episode")].find(row => /S1 E3/.test(row.textContent));
      episode.onclick(); // Reveal a spoiler-safe card first.
      episode.onclick();
    } else if (mode === "manual Next" || mode === "no movement" || mode === "retired session") {
      f.player.onclick({target:f.player.querySelector('[data-native-action="next"]')});
    } else {
      f.readStatus = () => eof("1");
      await pollStatus();
    }
    await flush(); await flush();
    const allowed = ["FA labelled","FB no language","My audio","manual Next","drawer jump","same pack","rotating hash","foreign",
      "server language","checked then lower"].includes(mode);
    const checked = allowed || mode.startsWith("server ") || mode.startsWith("checked then") ||
      ["ambiguous file", "lost viewer", "retired session"].includes(mode);
    assert.equal(f.web.length, Number(upgrade));
    if (upgrade) {
      assert.equal(f.web[0].url, direct.url);
      assert.deepEqual(f.web[0].options.fallbacks, [direct.url]);
      assert.equal(f.web[0].options.continuity.minimumFloor, 2160);
      assert.equal(f.web[0].options.continuity.episodeSiblings, true);
      assert.equal(f.web[0].options.episodeStart, mode === "direct drawer" ? "drawer" : "next");
      assert.equal(f.requests.filter(id => id === "tt9:1:" + target).length, 1);
    }
    assert.equal(f.creates.length, checked ? 2 : 1, f.requests.join(", "));
    assert.equal(f.urls.length, allowed ? 2 : 1);
    if (allowed) {
      assert.equal(f.urls[1], "http://127.0.0.1:49152/" + next.infoHash + "/" + next.fileIdx);
      assert.equal(f.starts[1], mode === "drawer jump" ? 75 : null, "only the chosen episode sends a start to mpv");
      assert.equal(f.requests.filter(id => id === "tt9:1:" + target).length, 1);
    }
  });
}

for (const action of ["EOF","Next","drawer"]) for (const mode of ["direct","playback","missing next","strict","wrong team","peer only"]) {
  test("desktop named successor uses the ready HTTP file without a peer job (" + action + ", " + mode + ")",async () => {
    const f = await setup("#/detail/series/tt9");
    // The real autoplay preference is scoped to the guest selected in this fixture's storage.
    f.profile = (await import("./profiles.ts")).activeProfile();
    f.metadata = {id:"tt9",type:"series",name:"Title",videos:[1,2,3].map(episode =>
      ({id:"tt9:1:"+episode,season:1,episode,title:"Part "+episode}))};
    const target = action === "drawer" ? 3 : 2;
    const ready = (n,playback) => {
      const filename = "Title.S01E0"+n+".1080p.WEB-DL.x264-" + (mode === "wrong team" && n !== 1 ? "Other" : "Crew") + ".mp4";
      const base = "https://cdn"+n+".invalid/" + (playback ? "api/v1/debrid/playback/config/-/FHBlQSm/" : "files/");
      return {name:"[RD+] 1080p",url:base+filename,behaviorHints:{filename}};
    };
    const first = ready(1,mode !== "playback"), next = ready(target,mode === "playback");
    if (mode === "missing next") first.behaviorHints.bingeGroup = "edition";
    else next.behaviorHints.bingeGroup = "edition";
    if (mode === "strict") { f.episodeSettings = {preferredAudioOnly:true}; next.name += " French"; }
    const peer = {...torrent,behaviorHints:{...next.behaviorHints}};
    f.rows = async id => id.endsWith(":1") ? rows(first) :
      [{...rows()[0],streams:mode === "peer only" ? [peer] : [peer,next]}];
    await open(); await press();
    const {url,options} = f.web[0];
    if (action === "EOF") assert.equal(options.upNext.automatic(),true);
    options.onSourceOutcome(url,{kind:"played",width:1920,height:1080},{language:"en",current:()=>true});
    if (action === "drawer") options.browse.play(options.browse.episodes()[2]);
    else options.onNextEpisode(action === "EOF" ? "eof" : undefined);
    await flush(); await flush();
    assert.deepEqual(f.starts,[]);
    assert.deepEqual(f.creates,[]);
    assert.equal(f.web[1]?.url,["direct","playback","missing next"].includes(mode) ? next.url : undefined);
    if (f.web[1]) assert.equal(f.web[1].options.episodeStart, action === "drawer" ? "drawer" : "next");
  });
}

for (const action of ["Next","EOF","viewer change"]) {
  test("revisit a checked Desktop episode after a return through Browse (" + action + ")", async () => {
    const f = await setup("#/detail/series/tt9");
    const fileName = n => "Title.S01E0" + n + ".2160p.WEB-DL.x264-Crew.mkv";
    const peer = n => ({ name:"4K", infoHash:(n === 1 ? "c" : "d").repeat(40), fileIdx:0,
      behaviorHints:{ filename:fileName(n), bingeGroup:"watched" } });
    f.rows = async id => rows(peer(+id.at(-1)));
    globalThis.fetch = async url => {
      const n = url.includes(peer(1).infoHash) ? 1 : 2;
      assert.equal(url,"http://127.0.0.1:49152/" + peer(n).infoHash + "/create");
      const response = new Response(JSON.stringify({infoHash:peer(n).infoHash,files:[{name:fileName(n),length:2345678901}]}));
      Object.defineProperty(response,"url",{value:url});
      return response;
    };
    const advance = async id => {
      for (const positionMs of [81000,84000,88000]) f.progress({payload:{sessionId:String(id),positionMs,durationMs:100000}});
      await flush();
    };
    const next = () => f.player.onclick({target:f.player.querySelector('[data-native-action="next"]')});
    await open();
    await press();
    await advance(1);
    next();
    await flush(); await flush();
    assert.deepEqual(f.starts,[75,null]);
    await advance(2);
    f.player.querySelector("#pl-browse").click();
    const episode = [...f.player.querySelectorAll(".pb-episode")].find(row => /S1 E1/.test(row.textContent));
    episode.onclick();
    if (episode.isConnected) episode.onclick();
    await flush(); await flush();
    assert.deepEqual(f.starts,[75,null,75]);
    await advance(3);
    f.resume = 42;
    if (action === "viewer change") f.account++;
    if (action === "EOF") {
      f.progress({payload:{sessionId:"3",positionMs:99000,durationMs:100000}});
      f.readStatus = () => eof("3");
      await pollStatus();
    } else next();
    await flush(); await flush();
    assert.deepEqual(f.starts,action === "viewer change" ? [75,null,75] : [75,null,75,42]);
  });
}

for (const action of ["double Next","drawer","Previous","Back","changed account","delayed repeat"]) {
  test("Desktop retains the mounted episode during a pending choice (" + action + ")", async t => {
    const f = await setup("#/detail/series/tt9");
    let now = Date.now();
    t.mock.method(Date,"now",() => now);
    const file = n => "Title.S01E0" + n + ".2160p.WEB-DL.x264-Crew.mkv";
    const peer = n => ({name:"4K",infoHash:String(n).repeat(40),fileIdx:0,
      behaviorHints:{filename:file(n),bingeGroup:"watched"}});
    f.rows = async id => rows(peer(+id.at(-1)));
    globalThis.fetch = async url => {
      const n = [1,2,3].find(i => url.includes(peer(i).infoHash));
      assert.equal(url,"http://127.0.0.1:49152/" + peer(n).infoHash + "/create");
      const response = new Response(JSON.stringify({infoHash:peer(n).infoHash,files:[{name:file(n),length:2345678901}]}));
      Object.defineProperty(response,"url",{value:url});
      return response;
    };
    const advance = async id => {
      for (const positionMs of [81000,84000,88000]) f.progress({payload:{sessionId:String(id),positionMs,durationMs:100000}});
      await flush();
    };
    const next = () => f.player.onclick({target:f.player.querySelector('[data-native-action="next"]')});
    await open();
    await press();
    await advance(1);
    next();
    await flush(); await flush();
    assert.deepEqual(f.starts,[75,null]);
    await advance(2);
    if (action === "double Next") {
      now += 400;
      next();
      await flush(); await flush();
      assert.deepEqual(f.starts,[75,null]);
      now += 1000;
      next();
      await flush(); await flush();
      assert.deepEqual(f.starts,[75,null,null]);
      return;
    }
    now += 1600;
    const pending = [];
    f.rows = id => new Promise(resolve => pending.push({id,finish:() => resolve(rows(peer(+id.at(-1))))}));
    next();
    await flush();
    assert.equal(pending[0].id,"tt9:1:3");
    now += 1600;
    if (action === "Back") await native.closeNative();
    else if (action === "changed account") f.account++;
    else if (action === "delayed repeat") next();
    else if (action === "Previous") assert.equal(native.nativeGamepadTarget()({action:"previous"}),true);
    else {
      f.player.querySelector("#pl-browse").click();
      const episode = [...f.player.querySelectorAll(".pb-episode")].find(row => /S1 E1/.test(row.textContent));
      assert.ok(episode);
      episode.onclick();
      if (episode.isConnected) episode.onclick();
    }
    await flush();
    const back = action === "Previous" || action === "drawer";
    assert.deepEqual(pending.map(x => x.id),back ? ["tt9:1:3","tt9:1:1"] : ["tt9:1:3"]);
    pending[0].finish();
    await flush(); await flush();
    if (back) {
      assert.deepEqual(f.starts,[75,null]);
      pending[1].finish();
      await flush(); await flush();
    }
    assert.deepEqual(f.starts,back ? [75,null,75] : action === "delayed repeat" ? [75,null,null] : [75,null]);
  });
}
