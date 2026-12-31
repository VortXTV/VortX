import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const api = () => import("./sourceShortlist.ts");
const file = (id, name = "Film 1080p English H.264 AAC", bytes = 3_000_000_000) => ({
  name, url: "https://media.invalid/" + id + ".mp4?key=never-copy",
  behaviorHints: { filename: "film.mp4", videoSize: bytes },
});
const group = (streams, base = "alpha") => ({ streams, base, addon: "Same" });
const params = (rows, watch = rows[0]) => ({
  groups: [group(rows)], watch, settings: { audioLang: "en", preferredQuality: 0, preferKeywords: "", sourceOrder: [] },
  allowed: () => true, episode: null, seconds: 7200,
});

test("only strict movie runtimes or measured file seconds permit a decimal GB per hour estimate", async () => {
  const { movieSeconds, streamCost } = await api();
  const film = { type:"movie", id:"one", runtime:"120 min" };
  assert.equal(movieSeconds(film), 7200);
  assert.equal(movieSeconds({...film,runtime:"1h 30m"}), 5400);
  for (const runtime of ["90", "1:20", "0 min", "90 min per episode", "12h 99m", "0.2 mins", "9000 min", 92]) {
    assert.equal(movieSeconds({...film,runtime}), undefined);
  }
  assert.equal(movieSeconds({...film,type:"series"}), undefined);
  assert.equal(movieSeconds({...film,behaviorHints:{isLive:true}}), undefined);
  const s = file("movie");
  assert.equal(streamCost(s, 7200), 1.5);
  for (const seconds of [undefined, -1, 0, Infinity, NaN, 90000]) assert.equal(streamCost(s, seconds), undefined);
  for (const bytes of [null, undefined, "3000000000", 0, -1, 1.5, Number.MAX_SAFE_INTEGER + 1]) {
    assert.equal(streamCost({...s,behaviorHints:{...s.behaviorHints,videoSize:bytes}},7200),undefined);
  }
  for (const patch of [
    {url:undefined,infoHash:"a".repeat(40)}, {url:"https://user@media.invalid/movie.mp4"},
    {url:"https://media.invalid/master.m3u8?source=.mp4"}, {url:"https://media.invalid/movie.mpd"},
    {url:"https://media.invalid/list.torrent"}, {rarUrls:[]}, {fileIdx:4}, {name:"Season pack S01 10 GB"},
    {name:"Film 2 GB",behaviorHints:{videoHash:"b".repeat(16)}}, {name:"Film 1080p S01E01-E12"},
    {behaviorHints:{...s.behaviorHints,filename:"collection.zip"}}, {externalUrl:s.url}, {sources:[]},
  ]) assert.equal(streamCost({...s,...patch},7200), undefined, JSON.stringify(patch));
});

test("untrusted, ambiguous, hidden, dead, low quality and conflicting-audio rows stay manual", async () => {
  const { shortlistIndex } = await api();
  const good = file("good");
  const invalid = [
    {url:undefined,infoHash:"a".repeat(40)}, {url:"magnet:?xt=example"}, {url:"https://user:pass@media.invalid/a.mp4"},
    {url:"https://media.invalid/list.nzb"}, {url:"https://media.invalid/list.torrent"}, {url:"https://media.invalid/play"},
    {ytId:"x"}, {externalUrl:"https://example.invalid/"}, {nzbUrl:"bad"}, {zipUrls:[]}, {drm:true},
    {behaviorHints:{notWebReady:true}}, {behaviorHints:{proxyHeaders:{}}}, {infoHash:"a".repeat(40),fileIdx:1},
    {name:"Film 1080p English CAM"}, {name:"Film 1080p English UNCACHED"}, {name:"Film 1080p English DTS"},
    {name:"Film 4K English 200 MB"}, {name:"Film 1080p English 720p"}, {name:"Film 1080p French"},
    {name:"Film English"}, {name:"Film 1080p"}, {name:"Film 1080p English French"},
  ].map((patch,i) => ({...file("bad"+i),...patch}));
  const hidden = file("hidden"), dead = file("dead"), blocked = file("blocked");
  const input = params([good, ...invalid, hidden, dead, blocked]);
  input.allowed = row => row !== hidden && row !== dead && row !== blocked;
  const result = shortlistIndex().collect(input);
  assert.deepEqual(result.rows.map(r=>r.stream), [good]);
  assert.deepEqual(result.qualities, ["1080p"]);
  assert.deepEqual(shortlistIndex().collect({...input,groups:[group([good]),group([good],"b")]}).rows, []);
});

test("only conflicting media leaves veto formats, and a locator never grants a badge", async () => {
  const { shortlistIndex, sourceTier, tierMatches } = await api();
  const marked = "Movie 1080p English H.264 AAC HDR10";
  const collect = row => shortlistIndex().collect(params([row])).rows;
  for (const tag of ["AV1.SDR", "AV1", "VP9", "H.264.SDR", "CAM", "WORKPRINT", "SAMPLE", "Trailer", "Extras", "Bonus"]) {
    const id = "Movie.1080p." + tag;
    assert.deepEqual(collect(file(id, marked)), [], "URL " + tag);
    const named = file("neutral", marked);
    named.behaviorHints.filename = id + ".mp4";
    assert.deepEqual(collect(named), [], "filename " + tag);
  }
  const good = file("AV1.SDR/Sample/Movie.1080p.x264.HDR10.cached", marked);
  good.url += "&note=CAM";
  assert.ok(tierMatches(collect(good)[0], {...sourceTier("1080p"), codec:"H.264", range:"HDR10"}));
  const [bare] = collect({...good, name:"Movie 1080p English AAC"});
  assert.equal(bare.codec, undefined);
  assert.deepEqual(bare.ranges, []);
  assert.equal(bare.instant, false);
});

test("only observed media tracks supply embedded language filters, and evidence never crosses a row or URL", async () => {
  const { sourceMeasurements } = await api();
  const measured = sourceMeasurements();
  const row = {...file("film"),subtitles:[{lang:"es",url:"https://example.invalid/s.vtt"}]};
  assert.equal(measured.get(row), undefined);
  measured.record(row, { seconds:5400, audio:["EN-gb","en","und","bad url","xy"], captions:["fr","ja","ja","https://bad.invalid"] });
  assert.deepEqual(measured.get(row), { seconds:5400, audio:["EN"], captions:["FR","JA"] });
  assert.equal(measured.get({...row}), undefined);
  row.url = file("other").url;
  assert.equal(measured.get(row), undefined);
});

test("distinct tiers, optional filters, the Watch floor and a stable cheaper sort only narrow the shortlist", async () => {
  const { shortlistIndex, sourceTier, pickShortlist, shortlistDefaults } = await api();
  const top = file("top", "Film 1080p English H.264 AAC HDR10", 6_000_000_000);
  const low = file("low", "Film 720p English H.264 AAC", 1_000_000_000);
  const match = file("match", "Film 1080p English AV1 AAC", 2_000_000_000);
  const unknown = file("unknown"); delete unknown.behaviorHints.videoSize;
  const input = params([top, low, match, unknown]);
  const apiIndex = shortlistIndex(), pool = apiIndex.collect(input);
  assert.deepEqual(pool.qualities, ["1080p"],"exclude heights blocked by the actual floor");
  const hd = sourceTier("1080p");
  const rules = { ...shortlistDefaults(), enabled:true, tiers:[sourceTier("4K"), hd] };
  const pick = (options={}) => pickShortlist(pool,{...rules,...options});
  assert.equal(pick().tier,2);
  assert.equal(pick().row.stream,top);
  assert.equal(pick({preferData:true}).row.stream,match);
  assert.equal(pick({tiers:[{...hd,codec:"AV1"}]}).row.stream,match);
  assert.equal(pick({tiers:[{...hd,range:"HDR10"}]}).row.stream,top);
  assert.equal(pick({tiers:[{...hd,language:"FR"}]}).tier,0);
  assert.equal(pick({tiers:[{...hd,instant:true}]}).tier,0);
  assert.equal(pick({tiers:[sourceTier("720p")]}).tier,0);
  assert.equal(pick({tiers:[sourceTier("720p")]}).row.stream,top);
  assert.equal(pick({enabled:false}),undefined);
  assert.deepEqual(input.groups[0].streams,[top,low,match,unknown]);
  assert.equal(apiIndex.collect({...input,groups:[group([low])]}).rows.length,0);
  assert.equal(pickShortlist(apiIndex.collect({...input,groups:[group([low])]}),rules),undefined);
});

test("add-on and release identity survive equal-quality ties, ambiguous installations stay manual", async () => {
  const { shortlistIndex, sourceTier, pickShortlist, shortlistDefaults } = await api();
  const first=file("other"), watched=file("saved"), other=file("other-cut");
  first.behaviorHints.bingeGroup="alternate";
  watched.behaviorHints.bingeGroup=other.behaviorHints.bingeGroup="kept";
  const input = {...params([],watched), groups:[group([first],"one"),group([other,watched],"two")]};
  const rules={...shortlistDefaults(),enabled:true,tiers:[sourceTier("1080p")]};
  const result=pickShortlist(shortlistIndex().collect(input), rules);
  assert.equal(result.row.stream,watched);
  assert.equal(result.row.group.base,"two");
  assert.equal(result.row.index,1);
  const cheaper = {...first, behaviorHints:{...first.behaviorHints,videoSize:800_000_000}};
  const diff = {...input,groups:[group([cheaper],"one"),group([watched],"two")]};
  assert.equal(pickShortlist(shortlistIndex().collect(diff),{...rules,preferData:true}).row.stream,watched);
  const cap = {...input,watch:undefined,settings:{...input.settings,preferredQuality:720}};
  assert.deepEqual(shortlistIndex().collect(cap).qualities,[]);
  assert.deepEqual(shortlistIndex().collect({...input,groups:[group([first]),group([watched])]}).rows,[]);
});

test("the resulting choice never relaxes the current episode, link claims or measured quality", async () => {
  const { shortlistIndex, sourceMeasurements } = await api();
  const first=file("S01E04","Film S01E04 1080p English H.264 AAC"), bad=file("S01E03","Film S01E03 1080p English H.264 AAC");
  const second=file("S01E04-alt","Film S01E04 1080p English H.264 AAC");
  const input={...params([first,bad,second]),episode:{id:"series:1:4",season:1,episode:4}};
  const observed=sourceMeasurements();
  observed.record(second,{seconds:1234,audio:["fr"],captions:["en"]});
  const index=shortlistIndex(observed);
  assert.deepEqual(index.collect(input).rows.map(r=>r.stream),[first]);
  observed.record(first,{seconds:1234,audio:["en"],captions:["en"],height:2160,width:3840});
  assert.deepEqual(index.collect(input).rows.map(r=>r.stream),[]);
});

test("a repeated projection reads each release once, including rejected rows", async () => {
  const { shortlistIndex } = await api();
  const rows=Array.from({length:400},(_,i)=>file(String(i),i%2 ? "Film 1080p English H.264 AAC" : "Film 1080p CAM"));
  const input=params(rows,rows[1]), index=shortlistIndex();
  let reads=0;
  for (const row of rows) {
    const name=row.name;
    Object.defineProperty(row,"name",{enumerable:true,get:()=>{reads++;return name;}});
  }
  assert.equal(index.collect(input).rows.length,200);
  const initial=reads;
  assert.equal(index.collect(input).rows.length,200);
  assert.ok(reads-initial < 20, "the projector reused the release analysis");
});

async function viewer() {
  const f = await fresh();
  f.local.values.set("vortx.web.profiles.v1",JSON.stringify([{id:"one",name:"A"},{id:"two",name:"B"},{id:"child",name:"C",kids:true}]));
  f.local.values.set("vortx.web.activeProfile.v1","one");
  f.vault.startSessionAuthority();
  const lib = await import("./sourceShortlist.ts"+f.query);
  return { ...f, ...lib, edit:(id="one")=>lib.shortlistEditor({id}) };
}
test("only bounded local profile preferences are saved, never a release, URL or duplicate tier", async () => {
  const { edit, local, sourceTier } = await viewer();
  const original=edit(), old=edit(), hd=sourceTier("1080p");
  assert.equal(original.value.enabled,false);
  const next={...original.value,enabled:true,tiers:[hd,{...hd,codec:"AV1"}]};
  for (const tiers of [[hd,hd],[hd,sourceTier("4K"),sourceTier("720p"),sourceTier("1440p")],
    [{...hd,quality:"secret"}],[{...hd,range:"<unsafe>"}],[{...hd,language:"URL"}],[{...hd,addon:"raw"}],[]]) {
    assert.equal(original.save({...next,tiers}), false);
  }
  assert.equal(original.save({...next,link:"https://example.invalid"}),false);
  assert.equal(original.save(next),true);
  assert.deepEqual(edit().value,next);
  assert.equal(old.save(next),false);
  const keys = [...local.values.keys()].filter(k=>k.startsWith("vortx.web.source-shortlist."));
  assert.equal(keys.length,1);
  assert.doesNotMatch(keys[0],/one/);
  local.values.set("vortx.web.activeProfile.v1","two");
  assert.equal(edit("two").value.enabled,false);
  local.values.set("vortx.web.activeProfile.v1","one");
  assert.equal(original.save(next),false);
  local.values.set(keys[0],JSON.stringify({...next,version:2}));
  assert.equal(edit(),null);
  assert.match(local.values.get(keys[0]),/"version":2/);
});
test("a reopened account keeps its tiers but a reset under the same IDs starts off", async () => {
  async function open(account, prior) {
    const f = await fresh();
    if (prior) f.local.values = new Map(prior);
    f.local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "one", name: "One", look: {} }]));
    f.local.setItem("vortx.web.activeProfile.v1", "one");
    seedOwned(account);
    f.vault.startSessionAuthority();
    await import("./store.ts" + f.query);
    const { shortlistEditor, sourceTier } = await import("./sourceShortlist.ts" + f.query);
    return { rows: f.local.values, edit: shortlistEditor({ id: "one" }), sourceTier };
  }
  const { rows, edit, sourceTier } = await open(session());
  assert.ok(edit.save({ ...edit.value, enabled: true, tiers: [sourceTier("1080p")] }));
  assert.ok((await open(session(), rows)).edit.value.enabled);
  const reset = await open(session("synthetic-a", 9), rows);
  assert.equal(reset.edit.value.enabled, false);
  assert.deepEqual(reset.edit.value.tiers, []);
});

for (const change of ["kids","owner","storage","account"]) {
  test("an active shortlist retires on "+change,async()=>{
    const { edit, local, sourceTier }=await viewer();
    const editor=edit();
    if (change==="kids") local.values.set("vortx.web.activeProfile.v1","child");
    if (change==="owner") window.dispatchEvent(new Event("vortx:profile-changed"));
    if (change==="storage") local.fault=()=>{throw Error("blocked");};
    if (change==="account") seedOwned(session("new"));
    const n=local.writes.length;
    assert.equal(editor.current(),false);
    assert.equal(editor.save({...editor.value,enabled:true,tiers:[sourceTier("1080p")]}),false);
    if (change==="kids") assert.equal(edit("child"),null);
    assert.equal(local.writes.length,n);
  });
}

test("deleting a profile clears only that viewer's opt-in and exports no shortlist rules",async()=>{
  const {edit,local,query,sourceTier}=await viewer();
  const profiles=await import("./profiles.ts"+query);
  const store=await import("./store.ts"+query);
  const first=edit();
  assert.equal(first.save({...first.value,layout:"compact"}),true);
  profiles.setActiveProfile("two");
  const other=edit("two");
  assert.equal(other.save({...other.value,enabled:true,tiers:[sourceTier("4K")]}),true);
  assert.doesNotMatch(store.exportBackup(),/source-shortlist|preferData/);
  profiles.deleteProfile("two");
  assert.equal([...local.values.keys()].filter(key=>key.startsWith("vortx.web.source-shortlist.")).length,1);
  assert.equal(edit().value.layout,"compact");
});

test("clear path, episode, pack, network and source-class conflicts veto assistance", async()=>{
  const {shortlistIndex,streamCost,sourceTier,pickShortlist,shortlistDefaults}=await api();
  const top=file("best","Film 1080p English Remux H.264 AAC", 6_000_000_000);
  const cheaper=file("cheap","Film 1080p English WEB-DL H.264 AAC",1_000_000_000);
  const pool=rows=>shortlistIndex().collect(params(rows));
  const prefs={...shortlistDefaults(),enabled:true,tiers:[sourceTier("1080p")],preferData:true};
  assert.equal(pickShortlist(pool([top,cheaper]),prefs).row.stream,top);
  for (const patch of [
    {url:"https://localhost/a.mp4"},{url:"https://local.lan/a.mp4"},{url:"https://127.0.0.1/film.mp4"},
    {url:"https://media.invalid/film.720p.mp4"},{url:"https://media.invalid/film.S01E02.mp4"},
    {name:"Film S01E02 1080p English H.264 AAC"},{name:"Film 1080p English H.264 AAC CD1"},
    {name:"Film 1080p English H.264 AAC 1 of 3"},{name:"Film 1080p English H.264 AAC Disc 2"},
    {behaviorHints:{...cheaper.behaviorHints,filename:"film.mkv"}},
  ]) {
    const row={...cheaper,...patch};
    assert.deepEqual(pool([row]).qualities,[],JSON.stringify(patch));
    assert.equal(streamCost(row,7200),undefined);
  }
});

test("an exact size cannot confirm an implausible film or use another episode's runtime", async()=>{
  const {shortlistIndex,streamCost}=await api();
  const actual=file("film","Film 1080p English H.264 AAC",650_000_000);
  const tiny=file("tiny","Film 1080p English H.264 AAC",9_000_000);
  const fake=file("fake","Film 4K English H.264 AAC",1_000_000_000);
  const short=file("series.S01E02","Series S01E02 1080p English H.264 AAC",210_000_000);
  const episode={id:"show:1:2",season:1,episode:2};
  assert.deepEqual(shortlistIndex().collect(params([actual,tiny,fake])).rows.map(row=>row.stream),[actual]);
  assert.equal(streamCost(short,1800,episode),.42);
  assert.equal(streamCost(short,1800,{...episode,episode:4}),undefined);
  assert.equal(streamCost(short,7200),undefined);
  assert.deepEqual(shortlistIndex().collect({...params([short]),episode}).qualities,["1080p"]);
});

test("if Watch is blocked, a valid high quality release still protects the fallback",async()=>{
  const {shortlistIndex}=await api();
  const blocked=file("blocked","Film 4K English H.264 AAC");
  const full=file("full"),low=file("low","Film 720p English H.264 AAC");
  const pool=shortlistIndex().collect({...params([blocked,low,full]),allowed:row=>row!==blocked});
  assert.deepEqual(pool.qualities,["1080p"]);
});

test("Watch protects source classes with identical badge labels and contradicting filenames have no cost", async()=>{
  const {shortlistIndex,streamCost}=await api();
  const web=file("web","Film 1080p English H.264 AAC WEB-DL");
  const rip=file("rip","Film 1080p English H.264 AAC WEBRip");
  assert.deepEqual(shortlistIndex().collect(params([web,rip])).rows.map(row=>row.stream),[web]);
  for (const filename of ["Film.720p.mp4","Film.4K.mp4"]) {
    assert.equal(streamCost({...web,behaviorHints:{...web.behaviorHints,filename}},3600),undefined);
  }
});

test("cost preferences still keep the same add-on when only its installation is known", async()=>{
  const {shortlistIndex,sourceTier,pickShortlist,shortlistDefaults}=await api();
  const chosen=file("watch"),saver=file("same","Film 1080p English H.264 AAC",1_500_000_000);
  const other=file("other","Film 1080p English H.264 AAC",900_000_000);
  const input={...params([],chosen),groups:[group([other],"other"),group([chosen,saver],"watch")]};
  const prefs={...shortlistDefaults(),enabled:true,tiers:[sourceTier("1080p")],preferData:true};
  assert.equal(pickShortlist(shortlistIndex().collect(input),prefs).row.stream,saver);
});

test("a catalogue title may contain a collection word only before its own year or episode", async () => {
  const {directPath} = await api();
  const {matchesResumeFile} = await import("./streamRanking.ts");
  for (const [title,episode] of [["Wolf Pack",{season:1,episode:2}],["Extras",{season:1,episode:2}],
    ["Trailer Park Boys",{season:1,episode:2}],["A Complete Unknown",null],["Bonus Track",null],["The Sample",null]]) {
    const file = title.replaceAll(" ",".") + (episode ? ".S01E02" : ".2024") + ".1080p.WEB-DL.H264-Crew.mp4";
    const row = filename => ({name:"1080p",url:"https://media.invalid/" + filename,
      description:filename,behaviorHints:{filename,videoSize:987654321}});
    assert.ok(directPath(row(file),episode,title),title);
    assert.equal(matchesResumeFile(row(file),episode,title),true,title);
    assert.equal(directPath(row(file),episode,"Another"),undefined);
    for (const suspect of [row(file.replace(".1080p",".Extras.1080p")),row(file.replace(".1080p",".Trailer.1080p")),
      row(file.replace(episode ? ".S01" : ".2024",episode ? ".Bonus.S01" : ".Bonus.2024"))]) {
      assert.equal(directPath(suspect,episode,title),undefined);
      assert.equal(matchesResumeFile(suspect,episode,title),false);
    }
    assert.equal(directPath({...row(file),url:"https://media.invalid/Pack/" + file},episode,title),undefined);
    assert.equal(matchesResumeFile({...row(file),description:file + "\nBonus"},episode,title),false);
  }
});
