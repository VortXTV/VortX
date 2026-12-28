import assert from "node:assert/strict";
import { test } from "node:test";
import { registerHooks } from "node:module";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
registerHooks({ resolve(name, context, next) {
  if (name === "hls.js" && context.parentURL?.includes("/views/liveRecordings.ts"))
    return { url: "data:text/javascript," + encodeURIComponent(`
      export default class {
        static isSupported() { return true; }
        static Events = { ERROR: "error" };
        on() {} loadSource() {} attachMedia() {} destroy() {}
      }
    `), shortCircuit: true };
  if (name === "../styles/live.css") return { url:"data:text/javascript,",shortCircuit:true };
  return next(name,context);
}});
const flush=()=>new Promise(resolve=>setImmediate(resolve));

test("guide grants only its selected installation and shows recording rules and visible local files", async t=>{
  const {local,query}=await fresh();
  const people = [{id:"first",name:"Viewer",look:{}},{id:"second",name:"Other",look:{}}];
  local.setItem("vortx.web.profiles.v1",JSON.stringify(people));
  local.setItem("vortx.web.activeProfile.v1","first");
  const transportUrl="https://guide.example/demo/manifest.json";
  local.setItem("vortx.web.addons.v1",JSON.stringify([transportUrl]));
  globalThis.HTMLElement=class extends EventTarget {
    volume = 1;
    async play() { this.startVolume = this.volume; }
  };
  const dom=createFakeDom({Base:HTMLElement});
  globalThis.document=dom.document;
  document.querySelector=s=>document.documentElement.querySelector(s);
  document.querySelectorAll=s=>document.documentElement.querySelectorAll(s);
  document.documentElement.style={setProperty(){},removeProperty(){}};
  Object.assign(window,{localStorage:local,setInterval:()=>1,clearInterval(){}});
  Object.assign(location,{hash:"#/live",href:"https://app.example/#/live"});
  globalThis.CSS={escape:String};
  globalThis.indexedDB={};
  const host=document.body.appendChild(document.createElement("main"));
  let now=Date.parse("2026-10-01T12:00:00Z");
  t.mock.method(Date,"now",()=>now);
  const addon={transportUrl,manifest:{id:"tv",name:"Channels",resources:["catalog","meta","stream"],catalogs:[{type:"tv",id:"all"}]}};
  const channel={id:"news",name:"Local News",type:"tv"};
  const videos=[0,1,2].map(i=>({id:"private-"+i,title:"Programme "+i,seriesId:"private-series",released:new Date(now+(i*30-5)*60000).toISOString()}));
  videos[1].recordable=false;
  const requests=[];
  globalThis.fetch=async url=>{
    requests.push(url);
    assert.equal(new URL(url).hostname,"guide.example");
    const data=url.includes("/catalog/")?{metas:[channel]}:{meta:{...channel,videos}};
    return Object.defineProperty(Response.json(data),"url",{value:url});
  };
  const {RecordingStore}=await import("./liveRecordingStore.ts"+query);
  const {renderLive,loadLive,liveChannelLookup}=await import("../views/live.ts"+query);
  const find=s=>document.querySelector(s);
  const click=s=>{const node=find(s);assert.ok(node,s);node.focus();node.click();};
  renderLive(host,[addon]);await loadLive([addon]);
  click('[data-action="live-view"][data-view="guide"]');
  await flush();
  const row=find('.live-chan-name');
  const route=row.getAttribute("href");
  location.hash=route;
  const initial=liveChannelLookup("tv","news").recording(transportUrl);
  const key=initial.station;
  const first=initial.programmes()[0];
  assert.equal(first.occurrence.stationKey,key);
  location.hash="#/live";
  const digest="a".repeat(32), file={id:digest,start:now,target:4,station:key,durations:[4],bytes:188};
  const shelf={rules:[],files:[file,{...file,id:"b".repeat(32),station:"station."+"c".repeat(64)}]};
  let closed=0, reads=0;
  t.mock.method(RecordingStore,"open",async()=>({
    async claim(row){assert.equal(row.id,digest);return true;},
    release(row){assert.equal(row.id,digest);},
    async list(){return shelf;},async add(rule){shelf.rules.push(rule);return shelf;},
    async cancel(){shelf.rules=[];return shelf;},async inspectPart(row) { assert.equal(row.id, digest); reads++; return new Uint8Array(188); },
    async manage(row, action, current) {
      assert.equal(row.id,digest); assert.ok(current());
      if (action === "remove") row.removed = true;
      else if (action === "restore") delete row.removed;
      else { assert.equal(action, "purge"); assert.ok(row.removed); shelf.files.shift(); }
      return shelf;
    }, close(){closed++;}
  }));
  document.documentElement.classList.add("tv");
  click('[data-action="live-open"][data-start]');
  click('[data-action="live-schedule-recording"]');
  await flush();
  assert.ok(find("#live-recordings"));
  const digit = keydown("1");
  document.activeElement.dispatchEvent(digit);
  assert.equal(location.hash, "#/live", "channel shortcuts stay behind the dialog");
  assert.equal(digit.defaultPrevented, false);
  click('[data-record="schedule"]');await flush();
  assert.equal(shelf.rules.length,1);
  assert.equal(shelf.rules[0].station,key);
  assert.equal(shelf.rules[0].event,first.occurrence.event);
  const savedRule=shelf.rules[0];
  assert.doesNotMatch(JSON.stringify(shelf.rules),/private|Local News|Programme/);
  assert.equal(document.querySelectorAll('[data-record="play"]').length,1,"unlisted station is hidden");
  click('[data-record="storage"]');await flush();
  assert.match(find("#live-recordings").textContent, /Complete.*188 B/);
  assert.equal(reads,1,"checks only an admitted recording");
  assert.equal(find('[data-record="copy"]'),null,"no picker available");
  click('[data-record="close"]');
  const {viewerLocal}=await import("./viewerLocal.ts"+query);
  const soundKey=viewerLocal("night-sound").key;
  const soundPrefs=JSON.stringify({enabled:false,start:1320,end:420,ceiling:75,codecs:0});
  local.setItem(soundKey,soundPrefs);
  click('[data-record="play"]'); await flush(); await flush();
  const video=find("#live-recordings video");
  assert.equal(video.startVolume,.75,"saved playback observes the ceiling before play");
  click('[data-record="night"]');
  assert.equal(video.volume,.5);
  video.volume=.9; video.dispatchEvent(new FakeEvent("volumechange"));
  assert.equal(video.volume,.5);
  video.volume=.3; video.dispatchEvent(new FakeEvent("volumechange"));
  click('[data-record="night"]');
  assert.equal(video.volume,.3,"a lower manual level wins");
  assert.equal(local.getItem(soundKey),soundPrefs);
  click('[data-record="close"]');
  video.volume=1; video.dispatchEvent(new FakeEvent("volumechange"));
  assert.equal(video.volume,1,"retired recording drops its observers");
  const create = document.createElement;
  document.createElement = function (tag) {
    const node = create.call(this,tag);
    if (tag==="audio") Object.defineProperty(node,"volume",{ get:()=>1,set(){} });
    return node;
  };
  click('[data-record="play"]'); await flush(); await flush();
  document.createElement = create;
  assert.equal(find('[data-record="night"]').hidden,true);
  find('[data-record="advance"]').focus();
  const move = key => window.dispatchEvent(Object.assign(new Event("keydown",{cancelable:true}),{key}));
  move("ArrowRight");
  assert.equal(document.activeElement.dataset.record,"close","TV skips an unavailable Night control");
  move("ArrowLeft");
  assert.equal(document.activeElement.dataset.record,"advance");
  click('[data-record="close"]');
  document.documentElement.classList.remove("tv");
  click('[data-record="delete"]');assert.equal(shelf.files.length,2);
  click('[data-record="confirm-delete"]');await flush();
  assert.equal(shelf.files.length,2);
  assert.equal(find('[data-record="play"]'),null);
  click('[data-record="restore"]');await flush();
  assert.ok(find('[data-record="play"]'));
  click('[data-record="delete"]');click('[data-record="confirm-delete"]');await flush();
  click('[data-record="purge"]');assert.equal(shelf.files.length,2);
  click('[data-record="keep"]');assert.equal(shelf.files.length,2);
  click('[data-record="purge"]');
  click('[data-record="confirm-purge"]');await flush();assert.equal(shelf.files.length,1);
  click('[data-record="cancel-rule"]');await flush();assert.equal(shelf.rules.length,0);
  click('[data-record="close"]');
  assert.equal(closed,1);
  location.hash=route;
  const lookup=liveChannelLookup("tv","news");
  assert.equal(lookup.recording("https://other.example/manifest.json"),undefined);
  const grant=lookup.recording(transportUrl);
  assert.equal(grant.station,key);assert.ok(grant.current());assert.equal(grant.programmes().length,3);
  grant.owner.database();
  assert.ok(grant.current(),"creating the first recorder slot preserves the selected station");
  assert.equal(requests.length,2,"library does not fetch from providers");
  const approvedAt=now;
  now+=16*60000;
  assert.equal(grant.programmes(approvedAt).length,3,"current session retains its verified guide");
  assert.equal(grant.programmes(now).length,0,"a fresh opt-in requires a fresh guide");
  now+=14*60000;
  assert.equal(grant.current(),false,"a future denied programme retires an active grant");
  assert.equal(lookup.recording(transportUrl).current(),false,"a stale listing still vetoes a new grant");
  now=approvedAt;
  location.hash="#/live";
  delete file.removed;
  shelf.files.unshift(file);
  shelf.rules.push(savedRule);
  const replacement={...addon,manifest:{...addon.manifest,id:"replacement"}};
  renderLive(host,[replacement]);await loadLive([replacement]);await flush();
  click('[data-action="live-recordings"]');await flush();
  assert.equal(document.querySelectorAll('[data-record="play"]').length,0,"replacement cannot play the old recording");
  assert.equal(document.querySelectorAll('[data-record="cancel-rule"]').length,0,"replacement cannot inherit a schedule");
  click('[data-record="close"]');
  location.hash=find(".live-chan-name").getAttribute("href");
  const next=liveChannelLookup("tv","news").recording(transportUrl);
  assert.notEqual(next.station,key);
  const replacementShow=next.programmes()[0];
  assert.notEqual(replacementShow.occurrence.event,first.occurrence.event);
  assert.notEqual(replacementShow.seriesKey,first.seriesKey);
  const {matches}=await import("./liveRecordingRules.ts"+query);
  assert.equal(matches(savedRule,replacementShow,now),false);
  assert.ok(next.current());
  local.setItem("vortx.web.activeProfile.v1","second");
  assert.equal(next.current(),false);
  assert.equal(grant.current(),false);
  assert.deepEqual(grant.programmes(),[]);
  renderLive(host,[]);
});
