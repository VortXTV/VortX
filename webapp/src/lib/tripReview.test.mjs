import assert from "node:assert/strict";
import { test } from "node:test";
import { registerHooks } from "node:module";
import { setMaxListeners } from "node:events";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

const mocks = {
  "../lib/addon": `export const fetchMeta=async()=>globalThis.listing,
    fetchStreams=async(_,type,id)=>{globalThis.lookups.push([type,id]);return globalThis.streams},
    fetchSimilar=async()=>[],fetchSubtitles=async()=>[];`,
  "../lib/trailer": 'export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>"en";',
  "../lib/player": `export const isPlayerOpen=()=>false,close=()=>{},setSkipSegments=()=>{},currentPlayToken=()=>1,
    play=async()=>{throw Error("unexpected playback")};`,
  "../lib/nativePlayer": 'export const playNative=()=>{throw Error("unexpected playback")}, releaseNative=()=>{};',
  "./board": 'export const posterCard=()=>"";',
};
registerHooks({resolve(name, context, next) {
  if (context.parentURL?.includes("/views/detail.ts?") && mocks[name])
    return {url:"data:text/javascript,"+encodeURIComponent(mocks[name]),shortCircuit:true};
  return next(name, context);
}});
const tick=()=>new Promise(resolve=>setImmediate(resolve));
const film=(id,name,runtime)=>({id,type:"movie",name,runtime});
const ep=(n,extra={})=>({id:"tt99:1:"+n,season:1,episode:n,title:"Hidden twist",released:"2022-02-01",...extra});
const series=(videos)=>({id:"tt99",type:"series",name:"Story",runtime:"45 min",videos});

async function setup(profile="one") {
  const {local,vault,query}=await fresh();
  setMaxListeners(40,window);
  local.setItem("vortx.web.profiles.v1",JSON.stringify([{id:"one",name:"Viewer",look:{}},
    {id:"two",name:"Other",look:{}},{id:"kid",name:"Child",kids:true,look:{}}]));
  local.setItem("vortx.web.activeProfile.v1",profile);
  vault.startSessionAuthority();
  globalThis.HTMLElement=class extends EventTarget {};
  globalThis.document=createFakeDom({Base:HTMLElement}).document;
  document.querySelector=s=>document.documentElement.querySelector(s);
  document.querySelectorAll=s=>document.documentElement.querySelectorAll(s);
  document.documentElement.style={setProperty(){},removeProperty(){}};
  document.visibilityState="visible";
  globalThis.location={hash:"#/library",origin:"https://app.invalid",href:"https://app.invalid/",search:""};
  globalThis.lookups=[];
  globalThis.streams=[];
  globalThis.fetch=()=>assert.fail("unexpected transport");
  const host=document.body.appendChild(document.createElement("main"));
  const store=await import("./store.ts"+query);
  const {openDetail,closeDetail,handleDetailClick}=await import("../views/detail.ts"+query);
  const {renderLibrary,disposeLibrary}=await import("../views/library.ts"+query);
  const panel=()=>host.querySelector(".trip-planner");
  const find=id=>panel()?.querySelector('[data-trip="'+id+'"]');
  const click=id=>{const node=find(id);assert.ok(node,id);node.focus();node.click();};
  const show=async meta=>{
    globalThis.listing=meta;
    location.hash="#/detail/"+meta.type+"/"+meta.id;
    await openDetail(host,[],meta.type,meta.id,null);await tick();
  };
  return {host,panel,find,click,show,query,store,local,close:()=>{closeDetail();disposeLibrary();},
    detail:handleDetailClick,library:()=>{location.hash="#/library";renderLibrary(host);}};
}

test("Library projects only confirmed saves, deduplicates movie aliases and keeps device planning out of sync", async () => {
  const f=await setup();
  f.local.setItem("vortx.web.library.v1",JSON.stringify([film("legacy","Unknown owner","50 min")]));
  const movie=film("tt0371746","Movie","75 min");
  f.store.toggleLibrary(film("tmdb:1726","Alias","60 min"));
  f.store.toggleLibrary(movie);
  f.store.toggleLibrary(film("different","Another"));
  f.store.recordProgress(movie,1800,4500);
  const before=[...f.local.values];
  f.library();
  f.click("toggle");
  assert.match(f.panel().textContent,/Movie/);
  assert.doesNotMatch(f.panel().textContent,/Alias|Unknown owner/);
  assert.match(f.panel().textContent,/45 min left/);
  assert.match(f.panel().textContent,/1 unknown times?/);
  f.click("size");
  assert.match(f.panel().textContent,/0 in plan/);
  assert.deepEqual([...f.local.values],before);
  f.local.setItem("vortx.web.activeProfile.v1","two");
  window.dispatchEvent(Object.assign(new Event("storage"),{key:"vortx.web.activeProfile.v1"}));
  assert.doesNotMatch(f.panel()?.textContent??"",/Movie|Another/);
  f.close();
});

test("series review excludes conflicts, hidden and unaired rows, skips acknowledged watches, and opens only on demand", async () => {
  const f=await setup();
  document.documentElement.classList.add("tv");
  const show=series([ep(3,{runtime:"30 min"}), ep(1,{runtime:"42 min"}), ep(2), ep(4,{isLive:true}),
    ep(5,{released:"2999-01-01"}), ep(6,{seriesId:"other"}), ep(7), ep(7), ep(8,{released:"2025-02-29"})]);
  await f.show(show);
  const before=[...f.local.values];
  f.click("toggle");
  f.click("next-1");
  let body=f.panel().textContent;
  assert.match(body,/S1 E1.*42 min left/s);
  assert.match(body,/S1 E2.*Time unknown/s);
  assert.match(body,/S1 E3/);
  assert.doesNotMatch(body,/Hidden twist|S1 E[45678]|45 min/);
  assert.match(body,/1 in plan/);
  assert.match(body,/unmetered/i);
  assert.deepEqual(lookups,[]);
  assert.deepEqual([...f.local.values],before);
  f.store.recordProgress({...show,resumeId:ep(1).id},1200,1200);
  assert.doesNotMatch(f.panel().textContent,/S1 E1/);
  assert.match(f.panel().textContent,/0 in plan/);
  f.store.recordProgress({...show,resumeId:ep(2).id},600,1800);
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  assert.match(f.panel().textContent,/S1 E2.*20 min left/s);
  f.click("open-0");await tick();
  assert.deepEqual(lookups,[["series",ep(2).id]]);
  f.close();
});

test("an activated review resets for children, viewer changes and private playback", async () => {
  const child=await setup("kid");
  await child.show(series([ep(1)]));
  assert.equal(child.find("toggle"),undefined);
  child.close();
  const f=await setup();
  await f.show(film("tt0371746","Title","110 min"));
  f.click("toggle");
  assert.match(f.panel().textContent,/Iron Man/);
  assert.match(f.panel().textContent,/110 min|1 h 50 min/);
  f.click("quality-720");
  const privateAction=f.host.querySelector('[data-action="private-playback"]');
  await f.detail(privateAction);
  assert.doesNotMatch(f.panel()?.textContent??"",/Iron Man/);
  await f.detail(privateAction);
  if(f.find("toggle")?.getAttribute("aria-expanded")==="false") f.click("toggle");
  assert.match(f.panel().textContent,/Iron Man/);
  const old=f.find("open-0")??f.find("open-1");
  f.local.setItem("vortx.web.activeProfile.v1","two");
  old.click();
  assert.doesNotMatch(f.host.textContent,/1 h 50 min left/);
  assert.equal(location.hash,"#/detail/movie/tt0371746");
  f.close();
});

test("planning quality accepts only explicit single-file sizes and leaves playback policy alone", async () => {
  const f=await setup();
  const {tripFileSizes}=await import("./sourceShortlist.ts"+f.query);
  const file=(n,bytes)=>({url:"https://media.invalid/movie.mp4?private=never-copy",name:"Film "+n+"p English H.264 AAC",
    behaviorHints:{filename:"film.mp4",videoSize:bytes}});
  const good=file(1080,2_000_000_000);
  const groups=[{base:"source",addon:"Source",streams:[good,file(720,1_000_000_000),
    {...good,url:"https://media.invalid/master.m3u8"}, {...good,url:undefined,infoHash:"a".repeat(40)},
    {...good,name:"Collection 1080p Season pack"},{...good,behaviorHints:{filename:"sample.mp4", videoSize:3e9}},
    {...good,behaviorHints:{filename:"film.mp4"}},{...good,drm:true}]}];
  const prefs={audioLang:"en",preferredQuality:2160,sourceOrder:[],preferKeywords:""};
  const input={groups,settings:prefs,episode:null,allowed:()=>true};
  const before=structuredClone({groups,prefs});
  assert.deepEqual(tripFileSizes(input,1080),[2e9]);
  assert.deepEqual(tripFileSizes(input,720),[1e9]);
  assert.deepEqual(tripFileSizes(input,2160),[]);
  assert.deepEqual(tripFileSizes({...input,allowed:()=>false},1080),[]);
  assert.deepEqual({groups,prefs},before);
  f.close();
});


test("controller Back collapses the active title and library checklist before leaving either route", async () => {
  const f=await setup();
  const {controllerNavigate}=await import("./tvnav.ts"+f.query);
  const title=film("tt0371746","Title","1 h");
  f.host.id="detail-host";
  f.host.classList.add("active");
  await f.show(title);
  f.click("toggle");
  f.click("time");
  assert.ok(controllerNavigate("back"));
  assert.equal(location.hash,"#/detail/movie/tt0371746");
  assert.equal(f.find("toggle").getAttribute("aria-expanded"),"false");
  assert.equal(document.activeElement,f.find("toggle"));
  f.close();
  f.host.id="main";
  f.host.classList.remove("active");
  f.store.toggleLibrary(title);
  f.library();
  f.click("toggle");
  assert.ok(controllerNavigate("back"));
  assert.equal(location.hash,"#/library");
  assert.equal(f.find("toggle").getAttribute("aria-expanded"),"false");
  f.close();
});

test("explicit estimates stay bound to their exact quality, never expose source text, and cannot survive viewer replacement", async () => {
  const f=await setup();
  const title=film("tt1000000","Local","75 min");
  const {getSettings}=await import("./settings.ts"+f.query);
  const before=getSettings().preferredQuality;
  globalThis.streams=[{transportUrl:"https://addon.invalid/manifest.json",addonName:"Provider",streams:[
    {url:"https://media.invalid/movie.mp4?key=hidden",name:"Film 1080p English H.264 AAC",
      behaviorHints:{filename:"film.mp4",videoSize:2_000_000_000}},
    {url:"https://media.invalid/other.mp4?key=hidden",name:"Film 1080p English H.264 AAC",
      behaviorHints:{filename:"film.mp4",videoSize:3_000_000_000}},
  ]}];
  await f.show(title);
  const requests=[...lookups];
  f.click("toggle");
  f.click("size");
  f.click("limit-4");
  assert.match(f.panel().textContent,/0 in plan/);
  assert.match(f.find("estimate").textContent,/3 GB/);
  f.click("estimate");
  assert.match(f.panel().textContent,/1 in plan/);
  assert.doesNotMatch(f.panel().innerHTML,/hidden|media\.invalid|movie\.mp4|Provider/);
  f.click("quality-720");
  assert.match(f.panel().textContent,/0 in plan/);
  f.click("quality-1080");
  assert.match(f.panel().textContent,/1 in plan/);
  assert.equal(getSettings().preferredQuality,before);
  assert.deepEqual(lookups,requests);
  f.local.setItem("vortx.web.activeProfile.v1","two");
  window.dispatchEvent(Object.assign(new Event("storage"),{key:"vortx.web.activeProfile.v1"}));
  f.local.setItem("vortx.web.activeProfile.v1","one");
  await f.show(title);
  f.click("toggle");
  f.click("size");
  f.click("limit-4");
  assert.match(f.panel().textContent,/0 in plan/);
  f.close();
});

test("a changed offer needs a new click and a hidden initial render still works on foreground", async () => {
  const f=await setup();
  const {mountWatchTrip}=await import("../views/tripReview.ts"+f.query);
  const life=new AbortController();
  let bytes=1e9;
  document.hidden=true;
  mountWatchTrip(f.host,life.signal,()=>true,{meta:film("tt3000000","Traveller","45 min"),episode:null,release:false,
    excluded:()=>false, sizes:()=>[bytes], open:()=>assert.fail("no navigation")});
  assert.doesNotMatch(f.host.textContent,/Traveller/);
  document.hidden=false;
  document.dispatchEvent(new FakeEvent("visibilitychange"));
  const click=action=>{const node=f.host.querySelector('[data-trip="'+action+'"]');assert.ok(node,action);node.click();};
  click("toggle");click("size");click("limit-5");
  bytes=4e9;
  click("estimate");
  assert.match(f.host.textContent,/0 in plan/);
  assert.match(f.host.textContent,/4 GB estimate/);
  click("estimate");
  assert.match(f.host.textContent,/1 in plan/);
  life.abort();
  assert.doesNotMatch(f.host.textContent,/Traveller/);
  f.close();
});

for (const route of ["Library", "Detail"]) test(route + " trip planner hides locators but preserves ordinary movie names", async t => {
  const f = await setup();
  t.after(f.close);
  const movie = film("syntheticmovie", "https://private.invalid/asset.mp4?token=synthetic", "90 min");
  if (route === "Library") {
    f.store.toggleLibrary(movie);
    f.store.toggleLibrary(film("ordinary", "The Secret Garden", "50 min"));
    f.store.toggleLibrary(film("ampersand", "Anna & the King", "80 min"));
    f.store.toggleLibrary(film("question", "What If?", "75 min"));
    f.library();
  } else await f.show(movie);
  if (f.find("toggle")) f.click("toggle");
  const panel = f.panel();
  assert.ok(panel);
  if (route === "Library") {
    assert.match(panel.textContent, /The Secret Garden/);
    assert.match(panel.textContent, /Anna & the King/);
    assert.match(panel.textContent, /What If\?/);
  }
  assert.doesNotMatch(panel.innerHTML, /private\.invalid|token=synthetic/);
});
