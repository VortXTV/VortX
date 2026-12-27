import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

const order = ["quality","range","audio","sourceType","codec","direct","size","seeders","languages"];
const pack = { version:1, style:"tinted", order, hidden:["range"], tints:{audio:"#E9AC55"} };
const prefix = "vortx.web.source-badges.";
const roster = "vortx.web.profiles.v1", selected = "vortx.web.activeProfile.v1";
const people = [{id:"one",name:"Viewer"},{id:"two",name:"Other"}];
async function fixture(signedIn = false) {
  const f = await fresh();
  f.local.values.set(roster, JSON.stringify(people));
  f.local.values.set(selected, "one");
  if (signedIn) seedOwned(session());
  f.vault.startSessionAuthority();
  const profiles = await import("./profiles.ts" + f.query);
  const badges = await import("./sourceBadges.ts" + f.query);
  return { ...f, profiles, badges, open: () => badges.badgePackEditor(profiles.activeProfile()) };
}

test("v1 packs require exactly nine distinct categories and canonical colours, with a 64 KiB byte limit", async () => {
  const { parseBadgePack, presetBadgePack } = await import("./sourceBadgePack.ts");
  const raw = JSON.stringify(pack);
  assert.deepEqual(parseBadgePack(raw.toLowerCase().replace("sourcetype","sourceType")), pack);
  assert.deepEqual(parseBadgePack(raw.padEnd(65536)), pack);
  assert.equal(parseBadgePack(raw.padEnd(65537)), null);
  for (const bad of [{version:2},{version:"1"},{style:"Tinted"},{style:1},{order:order.slice(1)},
    {order:[...order.slice(1),"audio"]},{hidden:["audio","audio"]},{hidden:["warning"]},{hidden:["cached"]},
    {hidden:null},{tints:[]},{tints:{audio:"#FFFFFF00"}},{tints:{range:"url(x)"}},{tints:{cached:"#abcdef"}},
    {tints:{quality:"#abcdef",size:1}},{other:"ignored"},{filters:[]},{style:undefined}]) {
    assert.equal(parseBadgePack(JSON.stringify({...pack,...bad})), null, JSON.stringify(bad));
  }
  assert.equal(parseBadgePack(raw.replace('"version":1','"version":2,"version":1')),null);
  assert.equal(parseBadgePack(raw.replace('"version":1','"version":1.0000000000000001')),null);
  for (const raw of ["", "[]", "null", "{}", "{", "true"]) assert.equal(parseBadgePack(raw),null);
  assert.deepEqual(presetBadgePack(pack,"all"),{...pack,hidden:[]});
  assert.deepEqual(presetBadgePack(pack,"essentials").hidden,["sourceType","codec","direct","seeders"]);
  assert.deepEqual(presetBadgePack(pack,"technical").order,["quality","codec","range","audio","sourceType","direct","size","seeders","languages"]);
  assert.deepEqual(pack.hidden,["range"]);
});

test("foreign filters only project known names, never status, patterns, actions or artwork", async () => {
  const { reviewBadgePack } = await import("./sourceBadgePack.ts");
  const projected = reviewBadgePack(JSON.stringify({ filters: [
    { name:"HEVC", isEnabled:true, tagColor:"#1234ac", pattern:"(", image:"https://example.invalid/icon" },
    { name:"Audio Format", isEnabled:false, tagColor:"#FFFFFF" },
    { name:"Cached", isEnabled:true, pattern:"(.*)+" },
    { name:"<img>", isEnabled:true },
  ] }));
  assert.equal(projected.projected,2);
  assert.equal(projected.pack.order[0],"codec");
  assert.deepEqual(projected.pack.hidden,["audio"]);
  assert.deepEqual(projected.pack.tints,{codec:"#1234AC",audio:"#FFFFFF"});
  assert.doesNotMatch(JSON.stringify(projected),/img|pattern|icon|Cached|https:/);
  for (const raw of [{filters:[]},{filters:[{name:"Cached",isEnabled:true}]},
    {version:2,...{filters:[{name:"HEVC",isEnabled:true}]}},{filters:[{name:"DV",isEnabled:"false"}]}]) {
    assert.equal(reviewBadgePack(JSON.stringify(raw)),null);
  }
});

test("only a user-specified public HTTPS JSON file is read, without credentials, redirects or unbounded responses", async () => {
  const { readBadgeLink } = await import("./sourceBadgeImport.ts");
  const calls = [], signal = new AbortController().signal;
  let reply;
  globalThis.fetch = async (url, options) => { calls.push([url,options]); return reply; };
  for (const url of ["http://site.example/test.json","https://user@site.example/test.json","https://site.example/test.json?key=secret",
    "https://site.example/test.json#private","https://127.0.0.1/test.json","https://host.local/test.json","https://[::1]/test.json",
    "https://localhost/test.json","https://a.example:8443/file.json","file:///file.json"]) {
    await assert.rejects(() => readBadgeLink(url,signal));
  }
  assert.equal(calls.length,0);
  const url = "https://site.example/public/test.json";
  reply = Response.json(pack);
  assert.deepEqual(JSON.parse(await readBadgeLink(url,signal)),pack);
  assert.equal(calls[0][1].credentials,"omit");
  assert.equal(calls[0][1].referrerPolicy,"no-referrer");
  assert.equal(calls[0][1].redirect,"error");
  assert.equal(calls[0][1].cache,"no-store");
  for (reply of [new Response(" ".repeat(65537)),new Response("{}",{status:206}),
    new Response("{}",{headers:{"Content-Length":"70000"}}),new Response(Uint8Array.of(255))]) {
    await assert.rejects(() => readBadgeLink(url,signal));
  }
  const abort = new AbortController();
  abort.abort();
  await assert.rejects(() => readBadgeLink(url,abort.signal));
  assert.equal(calls.length,5);
});

test("custom packs are local to a positive selection, survive a restart and reject stale, damaged or inaccessible records", async () => {
  const { open, local, profiles, query } = await fixture();
  const edit = open(), stale = open();
  assert.equal(edit.pack(),null);
  assert.equal(edit.save(pack),true);
  const key = [...local.values.keys()].find(k => k.startsWith(prefix));
  assert.match(key,/^vortx\.web\.source-badges\.[a-f0-9]{64}$/);
  assert.deepEqual(open().pack(),pack);
  assert.equal(stale.save({...pack,style:"plain"}),false);
  assert.equal(edit.save({...pack,hidden:["warning"]}),false);
  const store = await import("./store.ts" + query);
  assert.doesNotMatch(store.exportBackup(),/source-badges|E9AC55/);
  local.values.set(selected,"two");
  assert.equal(open().pack(),null);
  local.values.set(selected,"one");
  assert.equal(edit.save(null),false);
  assert.deepEqual(open().pack(),pack);
  const current = open();
  local.fault = (op,k) => { if (op === "get" && k === key) local.values.set(selected,"two"); };
  assert.equal(current.save(null),false);
  local.fault = undefined;
  local.values.set(selected,"one");
  assert.deepEqual(open().pack(),pack);
  local.values.set(key,'{"version":2}');
  assert.equal(open(),null);
  assert.equal(local.values.get(key),'{"version":2}');
  local.values.delete(key);
  profiles.setActiveProfile("two");
  assert.ok(open().save(pack));
  profiles.deleteProfile("two");
  assert.equal([...local.values.keys()].some(k => k.startsWith(prefix)),false);
});

test("binding changes, PIN, kids, pending and replacement sessions cannot see another profile's local badges", async () => {
  const { open, profiles, query } = await fixture(true);
  const store = await import("./store.ts" + query);
  const scope = "account." + session().account.id;
  function bind(binding, extra = {}) {
    const profile = { ...people[0], binding, look:{}, restricted:false, ...extra };
    profiles.setNativeProfiles(scope,[profile]);
    store.setNativeAccountProjection({scope,profiles:[profile]});
  }
  bind("first");
  const edit = open();
  assert.ok(edit.save(pack));
  bind("second");
  assert.equal(open().pack(),null);
  bind("first");
  assert.equal(edit.save(null),false);
  assert.deepEqual(open().pack(),pack);
  for (const extra of [{kids:true},{locked:true},{pending:true}]) {
    bind("first",extra);
    assert.equal(open(),null);
  }
  bind("first");
  seedOwned(session("replacement"));
  assert.equal(open(),null);
});

test("the in-player drawer uses the same layout without exposing private text or hiding provider, playing and warning labels", async () => {
  const { open, query } = await fixture();
  globalThis.HTMLElement = class {};
  const {document, FakeElement} = createFakeDom({Base:globalThis.HTMLElement});
  globalThis.document = document;
  FakeElement.prototype.append = function(...nodes) { for (const node of nodes) this.appendChild(node); };
  const host = document.createElement("div");
  document.body.appendChild(host);
  host.innerHTML = '<button id="pl-sources">Sources</button>';
  assert.ok(open().save({...pack,order:[...order].reverse()}));
  const { mountPlayerBrowser } = await import("./playerBrowseView.ts" + query);
  const facts = Object.freeze({quality:"4K",linkLabel:"Web link",pills:["DV","CAM"],facts:["HEVC","18.4 GB"],factsLine:"private"});
  const model = {current:()=>true,item:{name:"Title"},sources:()=>[
    {addon:"Example",current:true,stream:{name:"File",description:"https://private.invalid/x"},release:"Played fine",facts:()=>facts},
    {addon:"Example",current:false,stream:{name:"Alt"},release:"Unavailable",facts:()=>facts},
    {addon:"Example",current:false,stream:{name:"Other"},release:"https://private.invalid/t",facts:()=>facts},
  ]};
  const browser = mountPlayerBrowser(host,model,{allowed:()=>true,show:()=>{},seconds:()=>0});
  try {
    host.querySelector("#pl-sources").click();
    const button = host.querySelector(".pb-source");
    assert.match(host.textContent,/Example.*File.*Playing.*Web link/);
    assert.match(button.innerHTML,/data-badge="size".*data-badge="codec.hevc".*data-badge="quality.4k"/);
    assert.ok(button.querySelector('[data-badge="warning.cam"]'));
    assert.doesNotMatch(host.innerHTML,/private|range.dv/);
    assert.equal(button.querySelector(".qtag-played")?.textContent,"Played fine");
    assert.equal(host.querySelector(".qtag-dead")?.textContent,"Unavailable");
  } finally { browser.dispose(); }
});

test("custom rows reorder across the two lines, keep safety, provider and release labels, and have a matching spoken order", async () => {
  const { badges, query } = await fixture();
  const s = (await import("./settings.ts" + query)).getSettings();
  const facts = Object.freeze({quality:"4K",pills:["DV","CAM","<unknown>"],facts:["HEVC","18.4 GB","EN FR"],showsCached:true});
  for (const style of ["classic","plain","tinted"]) {
    const custom = {...pack,style,order:[...order].reverse()};
    const draw = badges.sourceBadgeRow(facts,true,undefined,"ADDON","TORRENT","FILTERED",custom);
    assert.match(draw.meta,/ADDON.*TORRENT.*FILTERED/);
    assert.doesNotMatch(draw.meta,/showsCached/);
    assert.match(draw.meta,/CACHED/i);
    assert.doesNotMatch(draw.meta,/range.dv|>DV<|<unknown>/);
    assert.match(draw.meta,/&lt;unknown&gt;/);
    assert.match(draw.speech,/Audio in English and French.*gigabytes.*HEVC.*4K Ultra HD/);
    assert.match(draw.speech,/cam/i);
    assert.equal(draw.quality,"");
    const summary = badges.sourceBadgeSummary(s,facts,style,custom);
    assert.doesNotMatch(summary,/range.dv|>DV<|unknown|cached.cached/);
    const allOff = badges.sourceBadgeSummary(s,facts,style,{...custom,hidden:order});
    assert.doesNotMatch(allOff,/HEVC|4K|gigabytes/);
    assert.match(allOff,/cam/i);
    assert.match(badges.sourceBadgeSummary(s,{...facts,pills:["DV"]},style,{...custom,hidden:order}),/hidden/i);
  }
});

test("foreign layouts reject ambiguous roots and duplicate members before selecting any category", async () => {
  const { reviewBadgePack } = await import("./sourceBadgePack.ts");
  const filter = '{"name":"DV","isEnabled":true}';
  const raw = '{"filters":[' + filter + ']}';
  for (const key of ["version","order","hidden","tints","style"]) {
    assert.equal(reviewBadgePack('{"' + key + '":null,' + raw.slice(1)),null,key);
  }
  for (const input of [
    '{"filters":[],"filters":[' + filter + ']}',
    '{"f\\u0069lters":[],"filters":[' + filter + ']}',
    raw.replace('"DV"','"Quality","name":"DV"'),
    raw.replace('true','false,"isEnabled":true'),
    raw.replace('true','false,"isEnabl\\u0065d":true'),
    raw.replace('true','true,"nested":{"flag":1,"flag":2}'),
    raw.replace('true','true,"tagColor":"#abcdef","tagColor":"#eeeeff"'),
  ]) assert.equal(reviewBadgePack(input),null,input);
  assert.ok(reviewBadgePack(JSON.stringify({filters:[
    {name:"DV",isEnabled:true,pattern:'"a":x{2}:\\d+',meta:{icon:"https://example.org/a.json"}},
    {name:"Audio Codec",isEnabled:true,meta:{icon:"any"}},
  ]})));
});

test("only the first matching filter controls a category, including its visibility and optional tint", async () => {
  const { reviewBadgePack } = await import("./sourceBadgePack.ts");
  const project = filters => reviewBadgePack(JSON.stringify({filters}));
  const first = { name:"DV", isEnabled:false };
  const next = { name:"HDR", isEnabled:true, tagColor:"#abcdef" };
  const chosen = project([first,next]);
  assert.equal(chosen.projected,1);
  assert.deepEqual(chosen.pack.hidden,["range"]);
  assert.deepEqual(chosen.pack.tints,{});
  assert.deepEqual(project([next,first]).pack.hidden,[]);
  assert.deepEqual(project([next,first]).pack.tints,{range:"#ABCDEF"});
  assert.deepEqual(project([{...next,tagColor:null}]).pack.tints,{});
  assert.equal(project([first,{...next,tagColor:12}]),null);
  assert.equal(project([first,{name:"unknown",isEnabled:true,tagColor:12}]),null);
  assert.deepEqual(project([first,{...next,tagColor:"ignored"}]).pack.tints,{});
  for (const tagColor of [12,false,"invalid","","#abc","#ffffff00",{},[],"#ﬀff000"]) {
    assert.equal(project([{...next,tagColor}]),null,JSON.stringify(tagColor));
  }
});

test("foreign names use the shared category spellings and ignore unsupported labels", async () => {
  const { reviewBadgePack } = await import("./sourceBadgePack.ts");
  const names = {
    quality:["quality","resolution","4k","2160p","1080p","720p"],
    range:["range","dynamic range","hdr","hdr10","HDR10+","DV","Dolby Vision"],
    audio:["Audio","Audio Codec","audio_format","Atmos","Dolby-Atmos","DTS","TrueHD"],
    sourceType:["Source Type","Source","Remux","Blu-Ray","WEB","WEB-DL"],
    codec:["Codec","Video Codec","HEVC","AV1","H264","H.264","H265","H.265"],
    direct:["direct"],size:["Size","file size"],seeders:["Seeders","seeds"],
    languages:["Language","Languages","Audio languages"],
  };
  const lookup = name => reviewBadgePack(JSON.stringify({filters:[{name,isEnabled:true}]}))?.pack.order[0];
  for (const [category, aliases] of Object.entries(names)) {
    for (const name of aliases) assert.equal(lookup(name),category,name);
  }
  for (const name of ["H..264","DV!","AC-3","Direct link","Cached","Unknown","WEBRip","4.K"]) {
    assert.equal(lookup(name),undefined,name);
  }
});
