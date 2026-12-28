import test from "node:test";
import assert from "node:assert/strict";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

test("source guidance uses a conservative label estimate and no network or decoder checks", async () => {
  const { assessment } = await import("./sourceGuidance.ts");
  const row = {name:"Film 1080p H.264 AAC", url:"https://media.invalid/film.mp4?key=mystery"};
  assert.equal(assessment(row).likely, true);
  assert.equal(assessment(row), assessment(row), "repeated filtering reuses the assessment");
  for (const other of [
    {name:"Unknown"}, {name:"Film 1080p H.264 no AAC"}, {name:"Film AV1 AAC"}, {name:"Film H264 x265 AAC"},
    {name:"Film H264 DTS"}, {name:"Film H264 AAC HDR10"}, {behaviorHints:{notWebReady:true}},
    {url:"https://media.invalid/film.mkv"}, {url:"https://media.invalid/unknown?download=film.mp4"},
    {url:undefined,infoHash:"a".repeat(40)},
  ]) {
    const result = assessment({...row,...other});
    assert.equal(result.likely,false,JSON.stringify(other));
    assert.doesNotMatch(result.reason, /media\.invalid|mystery/);
  }
  assert.match(assessment({...row,behaviorHints:{notWebReady:true}}).reason, /Add-on warns/);
  assert.match(assessment({...row,url:undefined,infoHash:"a".repeat(40)}).reason, /Desktop file/);
  const large = Array.from({length:1200}, (_,i)=>({...row, name:i%2 ? "Film 1080p H264 AAC" : "Film"}));
  assert.equal(large.filter(r=>assessment(r).likely).length, 600);
});

test("source guidance bounds observations, expires failures separately and keeps episodes and additions separate", async () => {
  const { startKey, startLog } = await import("./sourceGuidance.ts");
  let now = 100;
  const log = startLog(()=>now);
  const row = {name:"Film",url:"https://media.invalid/item?token=private"};
  const a = startKey("episode1", "a", row);
  const b = startKey("episode1", "b", row);
  const other = startKey("episode2", "b", row);
  assert.doesNotMatch(JSON.stringify(a), /media|private|episode/);
  log.record(a,"started");
  log.record(a,"network");
  assert.match(log.label(a), /Last to start here.*1 of 2 starts worked.*Recent network failure/);
  assert.equal(log.label(b),"");
  log.record(other,"started");
  assert.match(log.label(a), /Last to start/);
  now += 16*60*1000;
  assert.match(log.label(a), /Last to start/);
  assert.doesNotMatch(log.label(a), /failure/);
  log.record(b,"started");
  assert.doesNotMatch(log.label(a), /Last to start/);
  for (let i=0;i<100;i++) log.record(b,"started");
  assert.equal(log.label(a),"", "bounded tab history");
  now += 3*3600*1000;
  assert.equal(log.label(b),"");
});

test("source guidance in the player filters formats, counts providers, keeps focus and retires stale cards", async () => {
  const {query} = await fresh();
  globalThis.HTMLElement = class {};
  const {document,FakeElement} = createFakeDom({Base:globalThis.HTMLElement});
  globalThis.document = document;
  FakeElement.prototype.append = function(...nodes) { for (const node of nodes) this.appendChild(node); };
  const host = document.createElement("div");
  document.body.appendChild(host);
  host.innerHTML = '<button id="pl-sources">Sources</button>';
  const {mountPlayerBrowser} = await import("./playerBrowseView.ts"+query);
  let live=true, selected=0;
  const cards = ["A","B","B"].map((addon,i)=>({
    addon, current:i===0,stream:{name:"Film"},facts:()=>({quality:"720p",pills:[],facts:[],factsLine:""}),
    explain:()=>i===0?"Last to start here":"Compatibility unknown",select:()=>{selected++;return true;},
  }));
  const model = {current:()=>live,item:{name:"Film"}, compatibleOnly:false,
    sources:(_address,only)=>only ? cards.slice(0,1) : cards};
  const browser = mountPlayerBrowser(host,model,{allowed:()=>true,show:()=>{},seconds:()=>30});
  try {
    browser.open("sources",true);
    assert.match(host.textContent,/Last to start here/);
    assert.match(host.textContent,/3 sources · 2 add-ons/);
    const stale = host.querySelectorAll(".pb-source")[1];
    const toggle = host.querySelector(".pb-compatible");
    browser.gamepad({action:"moveUp"});
    assert.equal(document.activeElement,toggle);
    toggle.onclick();
    assert.equal(document.activeElement,toggle);
    assert.equal(host.querySelectorAll(".pb-source").length,1);
    assert.match(host.textContent,/Show all formats/);
    assert.equal(toggle.getAttribute("aria-pressed"),"true");
    stale.onclick();
    assert.equal(selected,0);
    toggle.onclick();
    assert.equal(host.querySelectorAll(".pb-source").length,3);
    live=false;
    toggle.onclick();
    assert.equal(host.querySelector(".pb-overlay"),null);
  } finally {browser.dispose();}
});

test("source guidance forgets a retired viewer even after A to B to A, and skips kids and blocked storage", async () => {
  const {query, local, vault} = await fresh();
  const profiles = "vortx.web.profiles.v1", active = "vortx.web.activeProfile.v1";
  local.values.set(profiles,JSON.stringify([{id:"one",name:"One"},{id:"two",name:"Two"},{id:"kids",name:"Child",kids:true}]));
  local.values.set(active,"one");
  vault.startSessionAuthority();
  const {viewerStarts,startKey} = await import("./sourceGuidance.ts"+query);
  const a = viewerStarts("one");
  const key = startKey("episode", "provider", {url:"https://media.invalid/file?token=private"});
  a().record(key,"started");
  assert.match(viewerStarts("one")().label(key),/Last to start/);
  const switchTo = id => {
    local.values.set(active,id);
    window.dispatchEvent(new Event("vortx:profile-changed"));
  };
  switchTo("two");
  assert.equal(a(),undefined);
  assert.equal(viewerStarts("two")().label(key),"");
  switchTo("one");
  assert.equal(a(),undefined);
  assert.equal(viewerStarts("one")().label(key),"");
  switchTo("kids");
  assert.equal(viewerStarts("kids"),undefined);
  switchTo("one");
  local.fault = () => {throw Error("unreadable");};
  assert.equal(viewerStarts("one"),undefined);
  assert.deepEqual(local.writes,[]);
});

test("source guidance retires an open result on account revision before the next key press", async () => {
  const {query} = await fresh();
  globalThis.HTMLElement = class {};
  const {document,FakeElement} = createFakeDom({Base:globalThis.HTMLElement});
  globalThis.document = document;
  FakeElement.prototype.append = function(...nodes) { for (const node of nodes) this.appendChild(node); };
  const host = document.createElement("div");
  document.body.appendChild(host);
  host.innerHTML = '<button id="pl-sources">Sources</button>';
  const {mountPlayerBrowser} = await import("./playerBrowseView.ts"+query);
  let live=true;
  const model = {current:()=>live,item:{name:"Film"},compatibleOnly:false,sources:()=>[
    {addon:"Example",current:true,stream:{name:"Film"},facts:()=>({quality:"720p",pills:[],facts:[],factsLine:""}),
      explain:()=>"Last to start here",select:()=>false},
  ]};
  const browser = mountPlayerBrowser(host,model,{allowed:()=>true,show:()=>{},seconds:()=>30});
  try {
    browser.open("sources");
    assert.match(host.textContent,/Last to start here/);
    live=false;
    window.dispatchEvent(Object.assign(new Event("storage"),{key:"vortx.session.v1"}));
    assert.equal(!!host.querySelector(".pb-overlay"),false);
  } finally {browser.dispose();}
});

test("source guidance does not infer a compatible container from a host, credentials or conflicting claims", async () => {
  const {assessment,startKey} = await import("./sourceGuidance.ts");
  const row = {name:"Movie H264 AAC",url:"https://media.invalid/film.mp4"};
  for (const patch of [{url:"https://film.mp4"},{url:"https://user:pw@media.invalid/film.mp4"},
    {name:"Movie H264 10-bit AAC"}, {name:"Movie H264 AAC AC-3"}, {name:"Movie H264 AAC DD+"},
    {name:"Movie H264 AAC",externalUrl:"https://other.invalid"}]) {
    assert.equal(assessment({...row,...patch}).likely,false,JSON.stringify(patch));
  }
  const edition = {...row,behaviorHints:{filename:"another.mp4"}};
  assert.notDeepEqual(startKey("film","a",edition),startKey("film","a",row));
});

test("source guidance reuses picker scores and makes automatic quality and language gaps explicit",async()=>{
  const {sourceExplanation} = await import("./sourceGuidance.ts");
  const {pickPreferred} = await import("./streamRanking.ts");
  const settings = {sourceOrder:["usenet","direct","debrid"],audioLang:"en",audioFallbackLang:"fr"};
  const rows = [
    {name:"Usenet Film 720p French",url:"https://media.invalid/a.mp4"},
    {name:"Usenet Film 720p French",url:"https://media.invalid/b.mp4"},
    {name:"Film 1080p English",url:"https://media.invalid/c.mp4"},
    {name:"Film 480p",url:"https://media.invalid/d.mp4"},
  ];
  const memory = {isEmpty:true,verdict:()=>null};
  const top = pickPreferred([{base:"a",addon:"A",streams:rows}],0,settings.sourceOrder,memory);
  assert.equal(top,rows[0]);
  const lines = rows.map(row=>sourceExplanation(row,top,settings,memory,false,true));
  assert.match(lines[0],/Watch pick.*Backup audio listed/);
  assert.match(lines[1],/Same rank/);
  assert.match(lines[2],/Lower in your source order/);
  assert.match(lines[3],/Manual only/);
});
