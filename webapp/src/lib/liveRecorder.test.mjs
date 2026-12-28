import assert from "node:assert/strict";
import { test } from "node:test";
import { fresh, deferred } from "./auth-adoption.fixtures.mjs";

const url = "https://watch.example/live/news.m3u8";
const station = "station." + "a".repeat(64);
const m3u8 = "#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-MEDIA-SEQUENCE:3\n#EXTINF:4,\na.ts\n";
async function setup(t) {
  const { query, local } = await fresh();
  window.setInterval=setInterval;
  local.setItem("vortx.web.profiles.v1",JSON.stringify([{id:"viewer",name:"Example",look:{}}]));
  local.setItem("vortx.web.activeProfile.v1","viewer");
  const previous = globalThis.indexedDB;
  globalThis.indexedDB = {};
  t.after(() => { globalThis.indexedDB = previous; });
  const { mountLiveRecorder } = await import("./liveRecorder.ts" + query);
  const { LiveReader } = await import("./liveRecording.ts" + query);
  const { RecordingStore, recordingOwner } = await import("./liveRecordingStore.ts" + query);
  let approved=true, clear=true, polls=0, available=true, active=false, notices=[], saved=[], closed=0;
  const gate=new AbortController();
  const owner = { url, station, signal:gate.signal, owner:recordingOwner(), current: () => approved, clear: () => clear, programmes: () => [] };
  const video = Object.assign(new EventTarget(), { isConnected:true, src:"blob:local", currentSrc:"blob:local",
    readyState:4, videoWidth:320, videoHeight:180, paused:false, currentTime:10, seekable:{length:1,start:()=>0,end:()=>30},
    play() { this.paused=false;return Promise.resolve(); }, pause() { this.paused=true; } });
  const normal=class {};
  const engine = { media:video, url, config:{ loader:normal, emeEnabled:false }, levels:[{}], currentLevel:0,
    latestLevelDetails:{ m3u8, url, live:true, fragments:[{start:0}], edge:30 }, liveSyncPosition:27,
    stopLoad(){ active=false; }, loadSource(source){ assert.equal(source,url); active=true; },
  };
  const store = { async claim(){ return available; }, async list(){return {files:[],rules:[]};},
    async append(capture,part){saved.push([capture.id,part.seq]);},close(){closed++;} };
  t.mock.method(RecordingStore,"open",async ()=>store);
  const calls=[];
  t.mock.method(LiveReader.prototype,"poll",async accept=>{
    polls++;
    assert.equal(active,false);
    calls.push(accept);
    await accept({seq:3,duration:4,data:new Uint8Array(188)},4);
    return 4;
  });
  const recorder=mountLiveRecorder(video,engine,owner,(badge,note)=>notices.push([badge,note]));
  t.after(()=>recorder.dispose());
  return {recorder,video,engine,normal,saved,notices,calls,store,gate,owner, get polls(){return polls;},get closed(){return closed;},
    deny(){approved=false;}, protect(){clear=false;},busy(){available=false;}};
}

test("opt-in is source-specific, stops default loading before capture, replays locally and releases on hide", async t=>{
  const {recorder,video,engine,normal,saved,...rest}=await setup(t);
  assert.match(recorder.menu(), /Time shift/);
  await recorder.act("approve");
  assert.equal(engine.config.loader,normal);
  await recorder.act("enable");
  assert.match(recorder.menu(), /permission/);
  recorder.dismiss();
  await recorder.act("approve");
  assert.equal(engine.config.loader,normal);
  await recorder.act("enable"); await recorder.act("approve");
  assert.notEqual(engine.config.loader,normal);
  assert.deepEqual(saved,[]);
  await recorder.act("record");
  await rest.calls[0]({seq:4,duration:4,data:new Uint8Array(188)},4);
  assert.equal(saved.length,1);
  await recorder.act("pause"); assert.ok(video.paused);
  await recorder.act("back"); assert.equal(video.currentTime,0);
  await recorder.act("edge"); assert.equal(video.currentTime,27);assert.equal(video.paused,false);
  await recorder.act("save");
  await rest.calls[0]({seq:5,duration:4,data:new Uint8Array(188)},4);
  assert.equal(saved.length,1);
  document.hidden=true;document.dispatchEvent(new Event("visibilitychange"));
  assert.equal(recorder.menu(),"");
  await assert.rejects(rest.calls[0]({seq:6,duration:4,data:new Uint8Array(188)},4));
  document.hidden=false;document.dispatchEvent(new Event("visibilitychange"));
  assert.equal(engine.config.loader,normal);
  assert.doesNotMatch(recorder.menu(),/Stop recording/);
});

test("revocation, wrong rendition, active receiver and another tab never start a capture",async t=>{
  const ui=await setup(t);
  const {recorder,video,engine}=ui;
  engine.latestLevelDetails.live=false;assert.equal(recorder.menu(),"");
  engine.latestLevelDetails.live=true;
  engine.latestLevelDetails.m3u8+="#EXT-X-KEY:METHOD=AES-128";assert.equal(recorder.menu(),"");
  engine.latestLevelDetails.m3u8=m3u8;
  video.remote={state:"connected"};assert.equal(recorder.menu(),"");
  delete video.remote;
  video.mediaKeys={}; assert.equal(recorder.menu(),"");
  delete video.mediaKeys;
  ui.busy();
  await recorder.act("enable");await recorder.act("approve");
  assert.equal(ui.polls,0);
  assert.ok(ui.notices.some(([,note])=>/another tab/i.test(note)));
  ui.protect();
  assert.equal(recorder.menu(),"");
  ui.deny(); await recorder.act("enable");await recorder.act("approve");
  assert.equal(ui.polls,0);
});

test("late storage approval cannot start a replaced or unmounted player",async t=>{
  const ui = await setup(t);
  const pending=deferred();ui.store.claim=()=>pending.promise;
  await ui.recorder.act("enable");
  const start=ui.recorder.act("approve");
  await new Promise(resolve=>setImmediate(resolve));
  ui.deny();ui.recorder.dispose();
  pending.resolve(true);await start;
  assert.equal(ui.polls,0); assert.ok(ui.closed);
});

test("a key request or permission withdrawal retires the local loader without exposing its segment names to the network",async t=>{
  const ui=await setup(t);
  await ui.recorder.act("enable");await ui.recorder.act("approve");
  assert.notEqual(ui.engine.config.loader,ui.normal);
  ui.gate.abort();
  assert.equal(ui.recorder.menu(),"");
  assert.equal(ui.closed,1);
  assert.notEqual(ui.engine.config.loader,ui.normal,"a stale retry must never contact synthetic paths");
  await assert.rejects(ui.calls[0]({seq:4,duration:4,data:new Uint8Array(188)},4));
  assert.deepEqual(ui.saved,[]);
});

test("actual guide matches save automatically only inside this permission session, and cancellation stops future writes",async t=>{
  const ui=await setup(t);
  const {ruleFor}=await import("./liveRecordingRules.ts");
  const show={start:Date.now()-1000,end:Date.now()+60000,occurrence:{stationKey:station,event:"b".repeat(64)},title:"Example"};
  const rule=ruleFor(show,{kind:"once",days:[],keyword:"",before:0,after:0,skipReruns:true});
  let rules=[rule];
  ui.owner.programmes=()=>[show];
  ui.store.list=async()=>({files:[],rules});
  await ui.recorder.act("enable");assert.equal(ui.saved.length,0);
  await ui.recorder.act("approve");
  assert.equal(ui.saved.length,1);
  rules=[];
  await ui.calls[0]({seq:4,duration:4,data:new Uint8Array(188)},4);
  assert.equal(ui.saved.length,1);
  assert.doesNotMatch(ui.recorder.menu(),/Stop recording/);
});

test("ambiguous or newly refused media is retired even if the profile and stream still match", async t => {
  const ui = await setup(t);
  let permitted = false;
  ui.owner.permits = () => permitted;
  assert.equal(ui.recorder.menu(), "");
  permitted = true;
  await ui.recorder.act("enable");
  await ui.recorder.act("approve");
  assert.match(ui.recorder.menu(), /4 sec buffered/);
  permitted = false;
  window.dispatchEvent(new Event("storage"));
  assert.equal(ui.closed, 1);
  assert.equal(ui.recorder.menu(), "");
});

test("a stale owner cannot continue playing a cached, formerly authorised window", async t => {
  const ui = await setup(t);
  await ui.recorder.act("enable");
  await ui.recorder.act("approve");
  ui.deny();
  await ui.recorder.act("edge");
  assert.equal(ui.video.paused, true);
  assert.ok(ui.closed);
});

test("time shift shows the last actual media download in MB/s, never local replay speed",async t=>{
  const ui=await setup(t);
  await ui.recorder.act("enable");await ui.recorder.act("approve");
  assert.doesNotMatch(ui.recorder.menu(), /MB\/s/);
  await ui.calls[0]({seq:4,duration:4,data:new Uint8Array(1000000)},4,500);
  assert.match(ui.recorder.menu(), /Last segment · 2.00 MB\/s/);
  await ui.recorder.act("stop");
  assert.doesNotMatch(ui.recorder.menu(), /MB\/s/);
});
