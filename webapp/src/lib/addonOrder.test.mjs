import test, { beforeEach, afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

// Real Add-ons, board, Discover, search, Detail, vault, profile and provider clients. No external requests.
registerHooks({ resolve(specifier, context, next) {
  if (specifier === "../styles/live.css") return { url:"data:text/javascript,", shortCircuit:true };
  if (specifier === "../lib/player" && context.parentURL.endsWith("detail.ts")) {
    return { url: "data:text/javascript," + encodeURIComponent(`
      export const play=async(url,title,options)=>globalThis.episodePlays.push(options);
      export const currentPlayToken=()=>globalThis.episodePlays.length;
      export const isPlayerOpen=()=>false, close=()=>{}, setSkipSegments=()=>{};`), shortCircuit:true };
  }
  if (specifier === "../lib/skip" && context.parentURL.endsWith("detail.ts")) {
    return { url:"data:text/javascript,export const fetchSkipSegments=async()=>[]", shortCircuit:true };
  }
  if (specifier === "../lib/trailer" && context.parentURL.endsWith("detail.ts")) {
    return { url: "data:text/javascript,export const resolveBackendTrailer=async()=>null,userTrailerLang=()=>'en'", shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement });
globalThis.document = dom.document;
document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
document.querySelector = selector => document.documentElement.querySelector(selector);
dom.FakeElement.prototype.insertAdjacentHTML = function (where, html) {
  assert.equal(where, "beforeend");
  this.innerHTML += html;
};
globalThis.location = { hash: "#/addons", href: "https://app.invalid/" };
globalThis.window = Object.assign(new EventTarget(), { setInterval:()=>1, clearInterval:()=>{}, clearTimeout:()=>{} });
globalThis.requestAnimationFrame = () => 0;
const saved = new Map();
let quota = false;
globalThis.localStorage = {
  getItem: k => saved.get(k) ?? null,
  setItem(k, v) { if (quota) throw Error("quota"); saved.set(k, v); },
  removeItem(k) { if (quota) throw Error("quota"); saved.delete(k); },
};
globalThis.sessionStorage = { getItem: () => null };
const rosterKey = "vortx.web.profiles.v1", selected = "vortx.web.activeProfile.v1";
const roster = [{ id: "one", name: "Owner", look: {} }, { id: "two", name: "Guest", look: {} }];
saved.set(rosterKey, JSON.stringify(roster));
const sessionKey = "vortx.session.v1";
const session = token => JSON.stringify({account:{id:"account"},token,dataKey:btoa("x".repeat(32))});
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const { renderAddons, wireAddons } = await import("../views/addons.ts");
const { renderBoardShell, loadBoard, disposeFeatured } = await import("../views/board.ts");
const { renderDiscoverShell, loadDiscover, loadMoreDiscover } = await import("../views/discover.ts");
const { renderSearchShell, loadSearch, loadMoreSearch, updateSearchSuggestions } = await import("../views/search.ts");
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const store = await import("./store.ts"), profiles = await import("./profiles.ts");
const host = document.body.appendChild(document.createElement("main"));
const tick = () => new Promise(resolve => setImmediate(resolve));
const installed = "vortx.web.addons.v1";
const make = (name, type="movie") => ({ transportUrl: "https://" + name + ".invalid/secret-" + name + "/manifest.json",
  manifest: { id: "shared", name, resources:["catalog","stream","meta"], catalogs:[{id:name, name, type, extraSupported:["search"]}] } });
const A = make("Alpha"), B = make("Bravo","series"), C = make("Charlie","tv");
const base = [A, B, C];
const allow = list => saved.set(installed, JSON.stringify(list.map(a=>a.transportUrl)));
const requests = [];
let pending, missingMeta, missingEpisodes;
const wait = (...ids) => { for (const id of ids) pending.set(id, Promise.withResolvers()); };
async function finish(...ids) { for (const id of ids) { pending.get(id).resolve(); await tick(); } }
globalThis.fetch = async url => {
  const { hostname, pathname } = new URL(url);
  const id = hostname.split(".")[0];
  if (pathname.endsWith("/manifest.json")) return Response.json({});
  requests.push([id, pathname]);
  await pending.get(id)?.promise;
  if (pathname.includes("/meta/") && id === missingMeta) return Response.json({});
  if (pathname.includes("/meta/series/") && id === missingEpisodes) {
    return Response.json({meta:{id:"tt123",type:"series",name:"Series"}});
  }
  if (pathname.includes("/meta/series/")) return Response.json({meta:{id:"tt123",type:"series",name:"Series",
    videos:[1,2].map(episode=>({id:"tt123:1:"+episode,season:1,episode,title:"Part "+episode}))}});
  if (pathname.includes("/meta/")) return Response.json({ meta:{id:"tt123", type:"movie", name:"Movie"} });
  if (pathname.includes("/stream/")) return Response.json({streams:[{name:"1080p", url:"https://media.invalid/"+id}]});
  const page = pathname.includes("skip=");
  return Response.json({metas:[{id:page?id+"-more":id, name:id, type:"movie"},
    {id:"overlap", name:"same-"+id, type:"movie"}]});
};
const show = (list=base) => { renderAddons(host,list,()=>assert.fail("unexpected account mutation")); wireAddons(host); };
const find = selector => host.querySelector(selector);
const panel = () => find("#addon-order");
const names = () => panel().querySelectorAll("[data-order-name]").map(n=>n.textContent);
const pick = task => click('[data-order-task="'+task+'"]');
const move = (index,dir="up") => click('[data-order-move="'+dir+'"][data-index="'+index+'"]');
function click(selector) {
  const button = find(selector);
  assert.ok(button && !button.disabled, "enabled " + selector);
  button.focus();
  button.click();
}
const local = () => [...saved].filter(([k])=>k.startsWith("vortx.web.addon-order."));
function arrange() {
  show();
  pick("catalog"); move(2); move(1);
  pick("stream"); move(1);
  pick("search"); move(2);
}
beforeEach(() => {
  quota=false; missingMeta=null; missingEpisodes=null; pending=new Map(); requests.length=0;
  for (const [k] of local()) saved.delete(k);
  saved.set(rosterKey, JSON.stringify(roster)); saved.set(selected,"one");
  allow(base);
  host.innerHTML="";
});
afterEach(() => { closeDetail(); });

test("guest orders stay independent on reload with opaque installation IDs, keyboard focus and per-task reset", () => {
  const original = saved.get(installed);
  show();
  assert.equal(local().length,0);
  pick("stream");
  assert.ok(find('[data-order-move="up"][data-index="0"]').disabled);
  assert.match(find('[data-order-move="up"][data-index="1"]').getAttribute("aria-label"), /Bravo/);
  const announcement = panel().querySelector('[role="status"]');
  move(1);
  assert.ok(announcement.isConnected, "the live status node survives a move");
  assert.ok(panel().contains(document.activeElement) && !document.activeElement.disabled);
  assert.match(panel().querySelector('[role="status"]').textContent,/Bravo/);
  pick("search"); move(2);
  pick("catalog"); move(2); move(1);
  show();
  assert.deepEqual(names(),["Charlie","Alpha","Bravo"]);
  pick("search"); assert.deepEqual(names(),["Alpha","Charlie","Bravo"]);
  pick("stream"); assert.deepEqual(names(),["Bravo","Alpha","Charlie"]);
  assert.equal(local().length,3);
  assert.doesNotMatch(JSON.stringify(local()), /secret|invalid|https|Alpha|Bravo|Charlie|shared|one/);
  assert.doesNotMatch(panel().innerHTML, /secret|invalid|https/);
  click("[data-order-reset]");
  assert.deepEqual(names(),["Alpha","Bravo","Charlie"]);
  pick("search"); assert.deepEqual(names(),["Alpha","Charlie","Bravo"]);
  assert.equal(saved.get(installed),original);
});

test("reverse completion keeps Home rails, Search, typeahead and real stream groups independent", async () => {
  arrange();
  wait("alpha","bravo","charlie");
  renderBoardShell(host,base);
  let loading=loadBoard(base);
  assert.deepEqual(requests.map(r=>r[0]), ["charlie","alpha","bravo"]);
  await finish("bravo","alpha","charlie"); await loading;
  for (const [i,id] of ["charlie","alpha","bravo"].entries()) assert.match(find("#rail-body-"+i).innerHTML, new RegExp(id));
  renderDiscoverShell(host,[A,make("Charlie")],"movie");
  assert.equal(find('[data-action="discover-catalog"]').textContent.trim(),"Charlie");
  requests.length=0; wait("alpha","bravo","charlie");
  renderSearchShell(host,"sample");
  loading=loadSearch(base,"sample",false);
  await finish("bravo","charlie");
  await loadMoreSearch();
  assert.equal(requests.length,3, "a partial first page cannot be requested twice");
  await finish("alpha"); await loading;
  const results = () => find("#search-grid").querySelectorAll("a").map(a=>a.getAttribute("href").split("/").pop());
  assert.deepEqual(results(),["alpha","overlap","charlie","bravo"]);
  assert.match(find("#search-grid").innerHTML,/same-alpha/);
  await loadMoreSearch();
  assert.deepEqual(results().slice(-3),["alpha-more","charlie-more","bravo-more"]);
  requests.length=0;
  await updateSearchSuggestions(base,"sample");
  assert.deepEqual(requests.map(r=>r[0]),["alpha","charlie"]);
  requests.length=0; wait("alpha","bravo","charlie");
  loading=openDetail(host,base,"movie","tt123",null);
  await finish("alpha"); await loading;
  assert.deepEqual(requests.filter(r=>r[1].includes("/stream/")).map(r=>r[0]),["bravo","alpha","charlie"]);
  await finish("charlie","bravo");
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.deepEqual(host.querySelectorAll('[data-action="filter"]').slice(1).map(n=>n.dataset.base),[B,A,C].map(a=>a.transportUrl));
});

test("search changes the one provider serving a type without adding requests, defaults stay progressive", async () => {
  const list=[A,make("Bravo"),C];
  renderSearchShell(host,"q"); wait("alpha");
  const initial=loadSearch(list,"q",false);
  await tick();
  assert.match(find("#search-grid").textContent,/charlie/);
  await finish("alpha"); await initial;
  assert.deepEqual(requests.map(r=>r[0]),["alpha","charlie"]);
  show(list); pick("search"); move(1);
  requests.length=0;
  renderSearchShell(host,"q");
  await loadSearch(list,"q",false);
  assert.deepEqual(requests.map(r=>r[0]),["bravo","charlie"]);
});

test("a renamed or duplicate install keeps its place, a removal drops out and a new provider follows", () => {
  arrange();
  const renamed = {...C, manifest:{...C.manifest,name:"Station"}}, D=make("Delta");
  allow([D,renamed,A]);
  show([D,A,renamed,A,B]);
  assert.deepEqual(names(),["Station","Alpha","Delta"]);
  move(2);
  assert.deepEqual(names(),["Station","Delta","Alpha"]);
  show([renamed,A,D]);
  assert.deepEqual(names(),["Station","Delta","Alpha"]);
});

test("same-name installs can move independently and only matching resources are offered", () => {
  const other=make("Other"); other.manifest.name=A.manifest.name;
  other.manifest.resources=["stream"];
  const list=[A,other]; allow(list); show(list);
  assert.deepEqual(names(),["Alpha"]);
  pick("search"); assert.deepEqual(names(),["Alpha"]);
  pick("stream"); assert.deepEqual(names(),["Alpha","Alpha"]);
  const labels = panel().querySelectorAll('[data-order-move="up"]').map(n=>n.getAttribute("aria-label"));
  assert.notEqual(labels[0],labels[1]);
  move(1); show(list.reverse()); pick("stream");
  assert.ok(find('[data-order-move="up"][data-index="0"]').disabled);
});

test("quota failure and a competing tab leave the visible positions and saved order intact", () => {
  show(); quota=true;
  move(1);
  assert.deepEqual(names(),["Alpha","Bravo","Charlie"]);
  assert.match(panel().querySelector('[role="status"]').textContent,/could|unable|save/i);
  assert.equal(local().length,0);
  quota=false;
  show(); move(1);
  const [[key]]=local();
  saved.set(key,"bad data");
  move(2);
  assert.equal(saved.get(key),"bad data");
  show(); assert.equal(find('[data-order-move="up"]:not([disabled])'),null);
});

test("guest switching away and back, lost permissions and a same-profile Kids flip retire old controls", () => {
  show();
  window.dispatchEvent(new Event("vortx:profile-changed"));
  move(1);
  assert.equal(local().length,0);
  show();allow([B,C]);move(1);
  assert.equal(local().length,0);
  allow(base);show();
  saved.set(rosterKey,JSON.stringify([{...roster[0],kids:true},roster[1]]));
  move(1); show();
  assert.equal(local().length,0);
  assert.equal(find('[data-order-move="up"]:not([disabled])'),null);
});

test("a different profile cannot see or overwrite a saved order, including late search responses", async () => {
  arrange();
  saved.set(selected,"two");show();assert.deepEqual(names(),["Alpha","Bravo","Charlie"]);
  saved.set(selected,"one");show();assert.deepEqual(names(),["Charlie","Alpha","Bravo"]);
  renderSearchShell(host,"q");wait("alpha","bravo","charlie");
  const loading=loadSearch(base,"q",false);
  saved.set(selected,"two");
  await finish("alpha","bravo","charlie");await loading;
  assert.doesNotMatch(find("#search-grid").textContent,/alpha|bravo|charlie/);
  await loadMoreSearch();
  assert.equal(requests.length,3);
});

for (const [name, retire] of Object.entries({
  "a missing local profile": () => saved.set(selected,"removed"),
  "a restricted profile": () => saved.set(rosterKey, JSON.stringify([{...roster[0],restricted:true},roster[1]])),
  "a replacement session before its event": () => saved.set(sessionKey,session("other")),
  "a deleted roster": () => saved.delete(rosterKey),
})) {
  test(name + " cannot send a query or open a stream listing", async () => {
    arrange(); retire();
    try {
      renderSearchShell(host,"private");
      await loadSearch(base,"private",false);
      await updateSearchSuggestions(base,"private");
      assert.equal(requests.length,0);
      assert.doesNotMatch(host.textContent,/alpha|bravo|charlie/);
      const { addonOrder } = await import("./addonOrder.ts");
      const order=addonOrder(base,"stream");
      assert.equal(order.current(),false);
      assert.deepEqual(order.addons,[]);
    } finally { saved.delete(sessionKey); }
  });
}

test("a retired order restores progressive default search after a complete reinstall", async () => {
  arrange();
  const fresh=[make("Delta"),make("Echo","series")];
  allow(fresh);
  renderSearchShell(host,"q");wait("delta");
  const initial=loadSearch(fresh,"q",false);
  try {
    await tick();
    assert.match(find("#search-grid").textContent,/echo/);
  } finally { await finish("delta");await initial; }
});

test("providers for types unreachable by search are not offered as search choices", () => {
  const only = make("Special","hidden-type");
  only.manifest.catalogs[0].extraRequired=["search"];
  const list=[A,B,only];
  allow(list);show(list);pick("search");
  assert.deepEqual(names(),["Alpha","Bravo"]);
});

test("Home retires visible rails while a permission refresh is still pending", async () => {
  renderBoardShell(host,base);
  await loadBoard(base);
  assert.match(find("#rail-body-0").innerHTML,/alpha/);
  allow([B,C]);
  window.dispatchEvent(new Event("vortx:addons-changed"));
  assert.equal(find("#rail-body-0"),null);
  assert.ok(find("#home-reload"));
});

test("a replacement installation between Home shell and load cannot reuse the old heading", async () => {
  const order = renderBoardShell(host,base);
  allow([B,C]);
  await loadBoard(base, order);
  assert.deepEqual(requests,[]);
  assert.equal(find("#rail-body-0"),null);
  assert.ok(find("#home-reload"));
});

test("removing a provider in another tab immediately retires visible sources", async () => {
  await openDetail(host,base,"movie","tt123",null);
  await tick();
  await handleDetailClick(find('[data-action="toggle-sources"]'));
  assert.ok(find(".stream-panel"));
  allow([B,C]);
  window.dispatchEvent(Object.assign(new Event("storage"),{key:installed}));
  assert.equal(find(".stream-panel"),null);
});

for (const revoked of [false,true]) {
  test("Find episodes " + (revoked ? "rejects a retired installation" : "uses its original installation"), async () => {
    missingEpisodes = "alpha";
    await openDetail(host,base,"series","tt123",null);
    const findEpisodes = find('[data-action="find-episodes"]');
    assert.ok(findEpisodes);
    if (revoked) window.dispatchEvent(new Event("vortx:addons-changed"));
    await handleDetailClick(findEpisodes);
    assert.deepEqual(requests.filter(([,path])=>path.includes("/meta/")).map(([name])=>name),
      revoked ? ["alpha"] : ["alpha","bravo"]);
    assert.equal(host.innerHTML.includes("Part 1"),!revoked);
  });
}

test("reopening the same title before it arrives reuses one read and only the latest Detail requests streams", async () => {
  wait("alpha");
  const first = openDetail(host,base,"movie","tt123",null);
  const next = openDetail(host,base,"movie","tt123",null);
  await finish("alpha");
  await Promise.all([first,next]);
  assert.equal(requests.filter(([,path])=>path.includes("/meta/")).length,1);
  assert.equal(requests.filter(([,path])=>path.includes("/stream/")).length,base.length);
  assert.match(host.innerHTML,/Movie/);
});

test("opening a Home seed transfers the pending provider read to Detail without transferring recommendations", async () => {
  assert.equal(store.toggleLibrary({id:"tt123",type:"movie",name:"Seed"}),true);
  wait("alpha");
  try {
    const board = loadBoard(base,renderBoardShell(host,base));
    await tick();
    const metadata = () => requests.filter(([,path])=>path.includes("/meta/")).map(([name])=>name);
    assert.deepEqual(metadata(),["alpha"]);
    disposeFeatured();
    const detail = openDetail(host,base,"movie","tt123",null);
    await finish("alpha");
    await Promise.all([board,detail]);
    assert.deepEqual(metadata(),["alpha"]);
    assert.match(host.innerHTML,/Movie/);
    assert.equal(find("#top-picks"),null);
  } finally { await finish("alpha");store.removeFromLibrary("tt123"); }
});

test("Home metadata skips a revoked installation and stops before a late fallback", async () => {
  assert.equal(store.toggleLibrary({id:"tt123",type:"movie",name:"Seed"}),true);
  missingMeta="bravo";
  allow([B,C]);wait("bravo");
  try {
    renderBoardShell(host,base);const loading=loadBoard(base);
    await tick();
    const metaHosts=()=>requests.filter(([,p])=>p.includes("/meta/")).map(([id])=>id);
    const first = metaHosts();
    saved.set(selected,"two");
    await finish("bravo");await loading;
    assert.deepEqual(first,["bravo"]);
    assert.deepEqual(metaHosts(),["bravo"]);
  } finally { await finish("bravo");saved.set(selected,"one");store.removeFromLibrary("tt123"); }
});

for (const timing of ["settled","awaiting","after settlement"]) {
  test("Next refreshes a prepared stream listing after the order changes while "+timing, async () => {
    show();pick("stream");move(1);
    const [[key]]=local();
    globalThis.episodePlays=[];
    await openDetail(host,base,"series","tt123",null);
    await handleDetailClick(find('[data-action="open-episode"]'));await tick();
    await handleDetailClick(find('[data-action="play-best"]'));await tick();
    const [play]=episodePlays;
    assert.equal(typeof play?.onPrepareNextEpisode,"function");
    requests.length=0;
    if (timing!=="settled") wait("alpha");
    play.onPrepareNextEpisode();await tick();
    const streams=()=>requests.filter(([,p])=>p.includes("/stream/")).map(([id])=>id);
    assert.deepEqual(streams(),["bravo","alpha","charlie"]);
    const getItem=localStorage.getItem;
    try {
      if (timing==="settled") saved.delete(key);
      play.onNextEpisode();
      if (timing==="awaiting") saved.delete(key);
      if (timing==="after settlement") localStorage.getItem=k=>{
        if (k===key) queueMicrotask(()=>saved.delete(key));
        return getItem(k);
      };
      if (timing!=="settled") await finish("alpha");
      await tick();await tick();
      assert.deepEqual(streams().slice(3),["alpha","bravo","charlie"]);
    } finally { localStorage.getItem=getItem; }
  });
}

test("guest retirement before a storage event, signed-in binding change and blocked vault deny stale writes", () => {
  const notify = () => window.dispatchEvent(Object.assign(new Event("storage"),{key:sessionKey}));
  show();saved.set(sessionKey,session("first"));move(1);
  assert.equal(local().length,0);
  notify();
  show();move(1);
  assert.equal(local().length,1);
  const before = JSON.stringify(local());
  saved.set(sessionKey,session("refreshed"));notify();move(1);
  assert.equal(JSON.stringify(local()),before);
  show();saved.set(sessionKey,"invalid");notify();move(1);
  assert.equal(JSON.stringify(local()),before);
  show();assert.equal(find('[data-order-move="up"]:not([disabled])'),null);
});

test("native disabled providers never reach controls or search, and profile bindings stay separate", async () => {
  saved.set(sessionKey,session("native"));
  window.dispatchEvent(Object.assign(new Event("storage"),{key:sessionKey}));
  const scope="account.account";
  const entries=base.map(addon=>({identity:addon.transportUrl,addon}));
  function project(binding, extra={}) {
    const profile={...roster[0],binding,main:true,restricted:false,settings:{disabledAddons:[B.transportUrl]},...extra};
    profiles.setNativeProfiles(scope,[profile]);
    store.setNativeAccountProjection({scope,profiles:[profile],ownerAddons:entries,addonsByProfile:{one:entries},
      addonOrderByProfile:{one:entries.map(e=>e.identity)},libraryByProfile:{},watchlistByProfile:{}});
  }
  try {
    project("binding-a");show();
    assert.deepEqual(names(),["Alpha","Charlie"]);
    pick("search");move(1);
    renderSearchShell(host,"sample");await loadSearch(base,"sample",false);
    assert.deepEqual(requests.map(r=>r[0]),["charlie","alpha"]);
    show();pick("search");assert.deepEqual(names(),["Charlie","Alpha"]);
    const original=JSON.stringify(local());
    project("binding-b"); move(1);
    assert.equal(JSON.stringify(local()),original);
    show();pick("search");assert.deepEqual(names(),["Alpha","Charlie"]);
    for (const extra of [{pending:true},{locked:true},{kids:true}]) {
      project("binding-a",extra);
      show();assert.equal(panel(),null);
      requests.length=0;
      renderSearchShell(host,"sample");await loadSearch(base,"sample",false);
      assert.deepEqual(requests,[],"a stale loaded array cannot overrule a blocked projection");
    }
  } finally { profiles.setNativeProfiles("",null);store.setNativeAccountProjection(null); }
});

test("delivered profile replacement with identical final storage retires the original controls", () => {
  show();
  for (const id of ["two","one"]) {
    saved.set(selected,id);
    window.dispatchEvent(Object.assign(new Event("storage"),{key:selected}));
  }
  move(1);
  assert.equal(local().length,0);
});

test("a removed search provider cannot return late suggestions or initiate the next lookup", async () => {
  arrange();renderSearchShell(host,"sample");
  wait("alpha");
  const lookup=updateSearchSuggestions(base,"sample");
  allow([B,C]);
  find("#search-suggest").innerHTML="New view";
  await finish("alpha");await lookup;
  assert.equal(find("#search-suggest").textContent,"New view");
  assert.deepEqual(requests.map(r=>r[0]),["alpha"]);
});

test("Discover keeps an explicit choice and never pages a no-longer-installed catalogue", async () => {
  const list = [A,make("Bravo"),make("Charlie")];
  show(list); move(2); move(1);
  renderDiscoverShell(host,list,"movie");
  await loadDiscover(list,"movie");
  const first = requests.at(-1)[0];
  assert.equal(first,"charlie");
  show(list); pick("search");move(1);
  renderDiscoverShell(host,list,"movie");
  await loadDiscover(list,"movie");
  assert.equal(requests.at(-1)[0],first);
  allow([A,B]);
  await loadMoreDiscover();
  assert.equal(requests.length,2);
});

test("Live keeps catalogue order when the last provider responds first, de-duplicating shared channels", async () => {
  const { renderLive, loadLive } = await import("../views/live.ts");
  const list = [make("Alpha","tv"),make("Bravo","tv"),C];
  show(list); move(2); move(1);
  renderLive(host,list);
  wait("alpha","bravo","charlie");
  const loading=loadLive(list);
  await finish("bravo","alpha","charlie");await loading;
  const labels = host.querySelectorAll('[data-action="live-open"]').map(node=>node.getAttribute("title"));
  assert.deepEqual(labels,["charlie","same-charlie","alpha","bravo"]);
});
