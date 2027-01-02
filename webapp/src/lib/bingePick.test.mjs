import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The next episode's automatic pick on the web: it follows the source being watched (its add-on, then its
// release), never trades an instant source for a P2P torrent, and never drops below the picture watched. Plus the
// moments the next episode is prepared, and how long a prepared one stays usable.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });

const { admittedGroups, bingePick, coldPick, coldSource, episodeBonus, episodeSiblings, episodeSource, peerEpisodeSource, noteEpisodeNumbers, preloadEpisodeFile, reanchor, sourceAnchor } = await import("./bingePick.ts");
const { pickPreferred, applyStreamFilters, pictureMode } = await import("./streamRanking.ts");
const { EMPTY_RELEASES } = await import("./usenetReleaseMemory.ts");
const timing = await import("./nextEpisodeTiming.ts");

const row = (name, extra = {}) => ({
  url: `https://media.invalid/${encodeURIComponent(name)}`, name, description: "English",
  behaviorHints: { bingeGroup: "edition" }, ...extra,
});
const group = (base, ...streams) => ({ base, addon: "Same name", streams });
const proof = (stream, preference = "en") =>
  sourceAnchor([{ transportUrl: "a", addonName: "Same name", streams: [stream] }], stream, preference);
const watched = (width = 1920, height = 1080) => reanchor(proof(row("1080p")), width, height);
const pick = (groups, w = watched(), maxRes = 0, releases = EMPTY_RELEASES) =>
  bingePick(groups, w, maxRes, undefined, releases, "")?.name;

const opaqueCode = "vT9wY5TqB1NE7-a3sKf2YmL9";
const codeFile = n => "Harbour.S02E0" + n + ".1080p.BluRay.REMUX.AVC-Group.mkv";
function serviceFile(n, address) {
  const filename = codeFile(n);
  return { name: "1080p", url: "https://media.invalid" + address.replace("$file", filename),
    behaviorHints: { filename, bingeGroup: "aggregate.invalid|1080p|BluRay REMUX|English" } };
}
function serviceSelector(first) {
  const watched = episodeSource([{ transportUrl: "a", addonName: "Installed", streams: [first] }], first, "en",
    { season: 2, episode: 2, id: "tt7:2:2" }, nextServiceEpisode, { width: 1920, height: 1080, language: "en" }, null);
  assert.ok(watched);
  return candidate => watched.member(candidate, nextServiceEpisode);
}
const nextServiceEpisode = { season: 2, episode: 3, id: "tt7:2:3" };

const chapter = (n, season = 1) => ({ id: "tt7:" + season + ":" + n, season, episode: n });
function numberedChapters(a,b) {
  const from = chapter(1,2), next = chapter(2,2);
  noteEpisodeNumbers("tt7",[{...from,absoluteNumber:a},{...next,absolute_number:b}],[from,next]);
  return { from,next };
}
const chapterName = n => "Harbour.S01E0" + n + ".1080p.WEB-DL.HEVC-Crew.mkv";
const chapterFile = (n, file = chapterName(n), path = encodeURIComponent(file)) =>
  ({ name:"[RD+] 1080p", url:"https://media.invalid/" + path, behaviorHints:{ filename:file, bingeGroup:"edition" } });
function recheck(first, rows, { previous = [first], from = chapter(1), next = chapter(2), language = "en", title } = {}) {
  const watched = episodeSource([{ transportUrl:"a", addonName:"Installed", streams:previous }], first, "en",
    from, next, { width:1920, height:1080, language, hls:first.url.endsWith(".m3u8") }, null, "next", title);
  return watched && episodeSiblings([group("a", ...rows)], watched, next, 0, [], EMPTY_RELEASES, "");
}

const packHash = "b".repeat(40);
for (const prefix of ["Kitchen Show •","Kitchen Show |","Kitchen Show • Harbour","Kitchen Show | 1080p · Harbour",
  "1.44 GB •","52m ·","English ·","TorBox · Harbour","1080p • Harbour"]) {
  test("a provider separator preserves the title before the chapter (" + prefix + ")", () => {
    const item = {...chapterFile(2),description:prefix + " S01E02"};
    assert.deepEqual(recheck(chapterFile(1),[item]),[item]);
    const clean = chapterFile(2,chapterName(2),"mirror/" + chapterName(2));
    if (prefix === "Kitchen Show •") assert.deepEqual(recheck(chapterFile(1),[item,clean]),[clean,item]);
  });
}
for (const heading of ["Folder FRENCH > ","Audio: French > ","Audio: French · ","Folder: FRENCH → "]) {
  test("a provider separator preserves an audio claim before the member (" + heading + ")", () => {
    const first = chapterFile(1), item = {...chapterFile(2),description:heading + chapterName(2)};
    const clean = chapterFile(2,chapterName(2),"d/b/" + chapterName(2));
    assert.deepEqual(recheck(first,[item,clean]),[clean,item]);
    assert.deepEqual(recheck(first,[clean,item],{language:"fr"}),[item,clean]);
  });
}

for (const [service,url] of [["tb","https://store-002.wnam.tb-cdn.io/dld/23?token=synthetic"],
  ["comet","https://comet.invalid/cfg/playback/" + "b".repeat(40) + "/0/1/1/2"]]) {
  test("provider handoff verifies the file behind an opaque " + service + " address", () => {
    const first = chapterFile(1,chapterName(1),"api/v1/proxy/e.data.sign/" + chapterName(1));
    const file = filename => ({ ...chapterFile(2,filename),url,name:"1080p WEB-DL" });
    first.name = "1080p WEB-DL";
    const right = file(chapterName(2));
    assert.deepEqual(recheck(first,[right]),[right]);
    for (const item of ["Harbour.S01E02-Crew.mkv","Harbour.S01E02.1080p-Crew.mkv",
      "Harbour.S01E02.WEB-DL-Crew.mkv","Harbour.S01E02.720p.WEB-DL-Crew.mkv",
      "Harbour.S01E02.1080p.WEB-DL-Other.mkv","Harbour.S02E02.1080p.WEB-DL-Crew.mkv"]) {
      assert.deepEqual(recheck(first,[file(item)]),[],item);
    }
  });
}

for (const service of ["comet","fusion","tb","ad","pm","easynews"]) {
  test("provider handoff requires the existing checks on a matched member (" + service + ")", () => {
    const base = "api/v1/proxy/e.data.sign/";
    const first = chapterFile(1,chapterName(1),base + chapterName(1));
    const file = chapterName(2);
    const hash = "b".repeat(40);
    const address = {
      comet: "https://comet.invalid/cfg/playback/" + hash + "/0/1/1/2/" + file,
      fusion: "https://fusion.invalid/streaming_provider/cfg/playback/realdebrid/" + hash + "/1/2/" + file,
      tb: "https://store-002.wnam.tb-cdn.io/dld/SyntheticB?token=synthetic",
      ad: "https://ab2c.debrid.it/dl/Code234/" + file,
      pm: "https://cdn2.energycdn.com/dl/Code234/2/1/Key.35/" + file,
      easynews: "https://members.easynews.com/dl/auto/auto/" + hash + ".mkv/" + file,
    }[service];
    const tag = ({ easynews:"",comet:"rd",fusion:"rd" })[service] ?? service;
    const right = { ...chapterFile(2),url:address };
    first.name = right.name = tag ? "[" + tag.toUpperCase() + "+] 1080p" : "1080p";
    assert.equal(preloadEpisodeFile(right,[]),false);
    const urls = [address.replace("https:","http:"),address.replace("https://","https://name@"),
      address.replace(/https:\/\/[^/]+/,"https://127.0.0.1"),address.replace(/https:\/\/[^/]+/,"https://media.invalid:9090"),
      address.replace(/^https:\/\/([^/]+)/,"https://$1:9443"),address + (address.includes("?") ? "&" : "?") + "redirect=true",
      address + (address.includes("?") ? "&" : "?") + "url=https://other.invalid",
      address.replace(/\/(playback|dl|dld)\//,"/resolve/other/"),address.replace(/\/(playback|dl|dld)\//,"/dl/arbitrary/")];
    if (service === "comet" || service === "fusion") {
      urls.push(address.replace("/1/2/","/1/3/"),address.replace("/1/2/","/2/2/"));
    } else urls.push(address.replace(/^https:\/\/([^/]+)/,"https://$1.invalid"));
    if (service !== "tb") urls.push(address.replace(file,chapterName(3)),address.replace("Crew","Other"));
    if (service === "tb") urls.push(address.split("?")[0],address + "&token=duplicate");
    if (service === "easynews") urls.push(address.replace(".mkv/",".mp4/"));
    const wrong = [...urls.map(url => ({...right,url})),{...right,sources:["tracker"]},{...right,name:"[ED+] 1080p"},
      {...right,behaviorHints:{...right.behaviorHints,filename:chapterName(3)}},
      {...right,behaviorHints:{...right.behaviorHints,bingeGroup:"somewhere else"}},
      {...right,behaviorHints:{...right.behaviorHints,proxyHeaders:{request:{Cookie:"test"}}}}];
    assert.deepEqual(recheck(first,wrong),[]);
    assert.deepEqual(recheck(first,[...wrong,right]),[right]);
  });
}

test("undated daily chapters prefer exact coordinates and then the nearest inferred day", () => {
  const from = chapter(1), next = chapter(2);
  noteEpisodeNumbers("tt7",[from,next],[from,next]);
  const daily = day => releaseFile("Night.Harbour","2026.03." + String(day).padStart(2,"0") + ".Guest");
  const near = daily(11), far = daily(27), exact = releaseFile("Night.Harbour","S01E02");
  const select = rows => recheck(daily(10),rows,{from,next});
  assert.deepEqual(select([far]),[far]);
  assert.deepEqual(select([far,near,exact]),[exact,near,far]);
  assert.deepEqual(select([near,far]),[near,far]);
  assert.deepEqual(select([daily(9),daily(10),releaseFile("Night.Harbour","S01E03")]),[]);
  const previous = episodeSource([{ transportUrl:"a", addonName:"Installed", streams:[far] }], far, "en",
    next, from, { width:1920, height:1080, language:"en" }, null, "drawer");
  assert.deepEqual(episodeSiblings([group("a",daily(9),near)],previous,from,0,[],EMPTY_RELEASES,""),[near,daily(9)]);
});
for (const separator of [" ",".","_","-"]) {
  test("episode annotation allows a distant running number but not an adjacent member (" + separator + ")", () => {
    const release = label => releaseFile("Harbour","S01E02" + separator + label);
    const first = chapterFile(1), running = release("(E12)");
    assert.deepEqual(recheck(first,[release("(E03)"),running]),[running]);
    if (separator === "-") return;
    const title = release("24");
    for (const next of [chapter(2),{...chapter(2),title:"24"}]) {
      assert.deepEqual(recheck(first,[release("03"),title],{next}),[title]);
    }
    assert.equal(recheck(releaseFile("Harbour","S01E01" + separator + "24"),[chapterFile(2)])?.length,1);
  });
}
for (const name of ["The.Office","Ghosts","Shameless","Being.Human"]) {
  test("a country suffix absent from both the watched file and catalogue cannot identify the edition (" + name + ")", () => {
    const title = name.replaceAll("."," "), neutral = releaseFile(name,"S01E01"), clean = releaseFile(name,"S01E02");
    const alternate = releaseFile(name + ".UK","S01E02");
    assert.deepEqual(recheck(neutral,[alternate,clean],{title}),[clean]);
    assert.deepEqual(recheck(neutral,[alternate],{title}),[]);
    assert.deepEqual(recheck(neutral,[alternate],{title:title + " (US)"}),[]);
    assert.deepEqual(recheck(releaseFile(name+".UK","S01E01"),[clean],{title}),[]);
  });
}

for (const token of ["FRENCH","GERMAN","iTALiAN","SPANISH","HINDI","RUS","ITA","VFF","TRUEFRENCH","LATINO",
  "DUBBED.FRENCH","FRENCH.REPACK","Half.Loop.FRENCH.PROPER","JAPANESE.HDR"]) {
  test("episode language immediately before the resolution yields to unlabelled audio (" + token + ")", () => {
    const first = chapterFile(1), clean = chapterFile(2), tagged = releaseFile("Harbour","S01E02",token+".");
    assert.deepEqual(recheck(first,[tagged,clean]),[clean,tagged]);
    assert.deepEqual(recheck(first,[tagged]),[tagged]);
  });
}
test("the heard language also wins before resolution while episode titles stay neutral", () => {
  const first = chapterFile(1), clean = chapterFile(2), french = releaseFile("Harbour","S01E02","FRENCH.");
  assert.deepEqual(recheck(first,[clean,french],{language:"fr"}),[french,clean]);
  for (const title of ["The French Connection","German Lessons","In French We Trust","French","Speak Spanish"]) {
    const file = releaseFile("Harbour","S01E02",title.replaceAll(" ",".") + ".");
    assert.deepEqual(recheck(first,[file,clean],{next:{...chapter(2),title}}),[file,clean]);
  }
});


for (const heading of ["S01 E02","S1 E2","S01.E02","S01 EP02","S01 • E02","S01 | E02","[S01 E02]",
  "📁 Harbour (2022) S01 • E02","🎬 Harbour (2022) 🍂 S01 🎞️ E02","S01-S02 • E02","S01 of 3 • E02",
  "Harbour (Apple TV+) S01","Harbour TV Series S01","Harbour MULTi S01","Harbour.iNTERNAL.S01",
  "{TGx} Harbour S01","Title: Half Loop","1.44 GB of 14 GB, Season 1","Episode 2 · Season 1",
  "💾 1.44 GB • S01 E02","⏱ 52m · S01 E02","🗣️ English · S01 E02","⚡ TorBox · Harbour S01 E02",
  "Harbour - Half Loop - S01 E02","Half Loop - S01E02","💾 1.4 GB (S01 pack)","📦 14.2 GB Season 1 Pack",
  "S01 pack","Cached S01 pack","Season pack S01 · file 2 of 9","Harbour Season Pack","Pack","Complete Pack",
  "📂 Harbour S01 1080p WEB-DL ┈➤ #","📁 Harbour.S01.1080p.WEB-DL-Crew/#","Harbour S01 1080p > #",
  "Harbour S01 1080p | #","Harbour S01 1080p - #","Harbour S01 1080p → #","Harbour S01 1080p » #",
  "Filename: #","Torrent: #","Release: #"]) {
  test("verified episode survives provider formatting (" + heading + ")", () => {
    const next = {...chapter(2),title:"Half Loop"};
    const file = chapterFile(2), other = chapterFile(2,chapterName(2).replace("Crew","Other"));
    file.description = heading.replace("#",chapterName(2));
    assert.equal(recheck(chapterFile(1),[other,file],{next,title:"Harbour"})?.[0],file);
    file.description += "\n" + chapterName(2);
    assert.equal(recheck(chapterFile(1),[file],{next,title:"Harbour"})?.[0],file);
  });
}
test("verified episode preserves independent heading and member conflicts", () => {
  for (const heading of ["S01 E03","S02 • E02","S01 E02-E03","S1 E22","S02 pack","Trailer > #",
    "Harbour S02 > #","Bonus","Other.Show.S01E02.1080p","Other.Show.S01E02.1080p.mkv / #", "Harbour S01E03 > #",
    "Harbour (1980) S01E02","Harbour UK S01 E02"]) {
    const item = {...chapterFile(2),description:heading.replaceAll("#",chapterName(2))};
    assert.deepEqual(recheck(chapterFile(1),[item],{title:"Harbour (2022)"}),[],heading);
  }
});
for (const line of ["Kitchen Show S01","Title: The 100","9-1-1 S01 COMPLETE","Best Match · Season 1","OVA","OVA 2","Movie",
  "Special","ONA","OAD","NCOP","Creditless"]) {
  test("a verified display heading stays secondary while a different anime work is refused (" + line + ")", () => {
    const anime = n => "[SubsPlease] Harbour - 0" + n + " (1080p) [ABCD123" + n + "].mkv";
    const name = /S01|Season|Title/.test(line) ? chapterName : anime;
    const first = chapterFile(1,name(1)), clean = chapterFile(2,name(2));
    const tagged = {...clean,url:clean.url.replace("invalid/","invalid/b/"),description:line + "\n" + name(2)};
    assert.deepEqual(recheck(first,[tagged,clean]),name === anime ? [clean] : [clean,tagged]);
    assert.deepEqual(recheck(first,[tagged]),name === anime ? [] : [tagged]);
  });
}
test("the local catalogue title can supply a year but cannot change the country's edition", () => {
  const file = n => chapterFile(n,chapterName(n).replace("Harbour","La.Casa.de.Papel"));
  const title = "Money Heist", first = file(1);
  const next = heading => ({...file(2),description:heading + " S01E02"});
  for (const heading of ["Money Heist","Money Heist (2017)","Money Heist 2017"]) {
    assert.equal(recheck(first,[next(heading)],{title})?.length,1);
  }
  for (const heading of ["Money Heist US","Money Heist UK"]) assert.deepEqual(recheck(first,[next(heading)],{title}),[]);
  first.description = "Money Heist (2017) S01E01";
  assert.deepEqual(recheck(first,[next("Money Heist (2021)")],{title}),[]);
});

for (const decoration of ["Server - 2","Runtime - 58 min","Audio - 6 ch","Grabs - 120","Age - 12 days",
  "Season - 1 Episode - #","Added 2026-12-30","alt.binaries.teevee - 2026-12-30","S01E0# • 1080p",
  "S01E0# • WEB-DL • 7.1 GB","S01E0# • Verlorene Seelen"]) {
  test("choice review keeps the verified filename beside " + decoration, () => {
    const file = n => ({ ...chapterFile(n), description:decoration.replace("#",n) });
    const right = file(2);
    assert.deepEqual(recheck(file(1),[file(3),right]),[right]);
  });
}
for (const style of ["📄 ","📁 ","📡 Nyaa • ","📦 "]) {
  test("choice review recognises the exact file after " + style, () => {
    const file = n => {
      const name = "[SubsPlease] Harbour - 0" + n + " (1080p) [ABCD123" + n + "].mkv";
      return { ...chapterFile(n,name),description:style + name };
    };
    const right = file(2);
    assert.deepEqual(recheck(file(1),[file(3),{...right,title:"[Other] Another.Show - 02 (1080p).mkv"},right]),[right]);
  });
}
for (const heading of ["Harbour S01E01~E10","Harbour S01E01 to E10","Harbour 1x01-1x10","Harbour Season 1 Episode 1-10",
  "[Crew] Harbour - 01-12 [1080p]","[Crew] Harbour - 01 ~ 12","Harbour S01+S02","Harbour S01-S03"]) {
  test("choice review splits a season heading from the single file (" + heading + ")", () => {
    const file = n => ({...chapterFile(n),description:heading + "\n" + chapterName(n)});
    const right = file(2), extra = {...right,description:heading + "\n" + chapterName(3)};
    assert.deepEqual(recheck(file(1),[file(3),extra,right]),[right]);
  });
}
for (const pattern of ["[GROUP] Harbour - 0# (1080p) [ABCD1234].mkv","Harbour.S01E0#.1080p.WEB-DL-GROUP[rartv].mkv",
  "Harbour.S01E0#.1080p.WEB-DL-GROUP[eztv.re].mkv","Harbour.S01E0#.1080p.WEB-DL-GROUP[TGx].mkv",
  "Harbour S01E0# (1080p WEB-DL x265 GROUP).mkv","Harbour.S01E0#.1080p.WEB-DL.x265 GROUP.mkv",
  "Harbour.S01E0#.1080p.WEB-DL-GROUP (1).mkv"]) {
  test("choice review ranks the witnessed team before capping siblings (" + pattern + ")", () => {
    const file = (n,team) => chapterFile(n,pattern.replace("#",n).replace("GROUP",team));
    const right = file(2,"NTb"), others = Array.from({length:11},(_,i) => file(2,"Others" + i));
    assert.equal(recheck(file(1,"NTb"),[...others,right])?.[0],right);
  });
}
for (const pattern of ["cfg/playback/HASH/0/I/1/N/FILE","playback/realdebrid/HASH/1/N/FILE","realdebrid/HASH/1/FILE",
  "HASH/12/1/FILE","play/realdebrid/KEY/HASH/1/N","a%2Fb/playback/kN/FILE","_token_a1b2c3N/proxy/stream/FILE",
  "proxy/stream/FILE?d=https://dl.invalid/KEYN/FILE","api/v1/proxy/e.a2V5NQ==.ZGF0YQ==/FILE"]) {
  test("choice review uses the actual service link only at play (" + pattern + ")", () => {
    const file = n => chapterFile(n,chapterName(n),pattern.replaceAll("FILE",chapterName(n)).replace("HASH",packHash)
      .replace("I",n-1).replace(/N(?=\/|$)/,n));
    const right = file(2);
    assert.equal(preloadEpisodeFile(right,[]),false);
    assert.deepEqual(recheck(file(1),[file(3),right]),[right]);
    if (pattern.startsWith("a%")) assert.deepEqual(recheck(file(1),[{...right,url:right.url.replace("a%2Fb","b%2Fa")}]),[]);
  });
}
for (const style of ["User-Agent","Accept","empty headers","index"]) {
  test("choice review retains benign file data only (" + style + ")", () => {
    const file = n => {
      const row = chapterFile(n);
      if (style === "index") row.fileIdx = n-1;
      else if (style === "empty headers") row.headers = {};
      else row.behaviorHints.proxyHeaders = {request:{[style]:style === "Accept" ? "*/*" : "Mozilla/5.0"}};
      return row;
    };
    const right = file(2);
    assert.deepEqual(recheck(file(1),[file(3),right]),[right]);
    assert.equal(preloadEpisodeFile(right,[]),false);
    const forged = file(2);
    forged.behaviorHints.proxyHeaders = {request:{"Accept":"*/*\r\nX-Other: forged"}};
    assert.deepEqual(recheck(file(1),[forged]),[]);
  });
}
for (const [firstValue,secondValue] of [[13,14],[1100,1101]]) {
  test("choice review compares the running chapters of this same release (" + firstValue + ")", () => {
    const make = n => chapterFile(n,"[Crew] Harbour - " + n + " (1080p).mkv");
    const from = firstValue === 13 ? chapter(1,2) : chapter(9,21);
    const next = chapter(from.episode+1,from.season);
    noteEpisodeNumbers("tt7",[from,next],[from,next]);
    const right = make(secondValue);
    assert.deepEqual(recheck(make(firstValue),[make(firstValue),make(secondValue+1),make(next.episode),right],{from,next}),[right]);
  });
}
for (const withUTC of [true,false]) {
  test("choice review compares the air day of a daily show (UTC=" + withUTC + ")", () => {
    const release = day => releaseFile("Night.Harbour","2026.03." + day + ".Guest");
    const video = n => ({ ...chapter(n), released:withUTC ? "2026-03-" + (10+n) + "T03:35:00Z" : undefined });
    const from = video(1), next = video(2);
    noteEpisodeNumbers("tt7",[from,next],[from,next]);
    const right = release(11);
    assert.deepEqual(recheck(release(10),[release(9),release(10),right],{from,next}),[right]);
    if (withUTC) assert.deepEqual(recheck(release(10),[release(12)],{from,next}),[]);
  });
}
test("choice review keeps direct playback and a witnessed HLS rendition on the same release", () => {
  const right = chapterFile(2,chapterName(2),"v/abc/master.m3u8");
  const other = chapterFile(2,chapterName(2).replace("Crew","Other"),"v/abc/master.m3u8");
  assert.deepEqual(recheck(chapterFile(1),[other,right]),[right]);
  assert.deepEqual(recheck(chapterFile(1),[other]),[]);
});
test("an HLS master can address a numbered episode and copy with independent file proof", () => {
  const first = chapterFile(1);
  const target = chapterFile(2,chapterName(2),"v/2/1/master.m3u8");
  assert.deepEqual(recheck(first,[target]),[target]);
  assert.equal(preloadEpisodeFile(target,[]),false);
  const third = chapterFile(3,chapterName(3),"v/3/2/master.m3u8");
  assert.deepEqual(recheck(target,[third],{from:chapter(2),next:chapter(3)}),[third]);
});
test("an HLS copy number never excuses a mismatched episode or an unrelated selector", () => {
  const first = chapterFile(1);
  const file = chapterName(2);
  const path = "v/2/1/master.m3u8";
  for (const label of [chapterName(3),file.replace("S01","S02"),file.replace("S01",""),
    file.replace("Harbour","Other"),"S01E02.1080p.WEB-DL.HEVC-Crew.mkv"]) {
    assert.deepEqual(recheck(first,[chapterFile(2,label,path)]),[],label);
  }
  for (const other of ["v/1/2/master.m3u8","v/3/1/master.m3u8","v/2/0/master.m3u8","v/2/1/index.m3u8",
    "v/2/1/" + file,"v/2/1/master.m3u8?episode=3","tt7/2/1/master.m3u8","other/2/1/master.m3u8"]) {
    assert.deepEqual(recheck(first,[chapterFile(2,file,other)]),[],other);
  }
  const target = chapterFile(2,file,path);
  const fromHLS = chapterFile(1,chapterName(1),"v/1/1/master.m3u8");
  for (const row of [chapterFile(2,file.replace("-Crew","-Other"),path),
    { ...target, name:"[TB+] 1080p" }, { ...target, name:"1080p" },
    { ...target, url:target.url.replace("media.invalid","other.invalid") },
    { ...target, url:target.url.replace("media.invalid","media.invalid:9876") },
    { ...target, url:target.url.replace("media.invalid","127.0.0.1") }]) {
    assert.deepEqual(recheck(fromHLS,[row]),[],row.url);
  }
  const unknown = chapterFile(2,file,path);
  delete unknown.behaviorHints.filename;
  assert.deepEqual(recheck(first,[unknown]),[]);
});
function cachedTorbox(n, changes = {}) {
  const hash = String(n).repeat(40);
  const file = chapterName(n).replace(".mkv",".mp4").replace("Harbour.","Harbour ");
  const encoded = encodeURIComponent(file);
  const { inner = encoded, outer = encoded, hint = file, index = "3", group = "torrentio|" + hash,
    provider = "torbox", slot = "fixture", digest = hash } = changes;
  const item = chapterFile(n, hint, ["resolve",provider,slot,digest,inner,index,outer].join("/"));
  item.name = "[TB+] Torrentio 1080p";
  item.behaviorHints.bingeGroup = group;
  return item;
}

test("cached TorBox checks the selected name, index and upload before using a resolver answer", () => {
  const first = cachedTorbox(1), right = cachedTorbox(2);
  const encoded = encodeURIComponent(right.behaviorHints.filename);
  const contrary = [cachedTorbox(2,{inner:encoded.replace("Crew","Other")}),
    cachedTorbox(2,{inner:encoded.replace("Harbour","Another")}), cachedTorbox(2,{inner:encoded.replace("E02","E03")}),
    cachedTorbox(2,{inner:encoded.replaceAll("%20","+")}), cachedTorbox(2,{inner:encoded.replaceAll("%20","%2520")}),
    cachedTorbox(2,{index:"x"}), cachedTorbox(2,{index:"-1"}), cachedTorbox(2,{digest:"3".repeat(40)}),
    cachedTorbox(2,{index:"999999999999999999"}), cachedTorbox(2,{slot:"other"}), cachedTorbox(2,{provider:"realdebrid"}),
    {...right,url:right.url.replace("media.invalid","another.invalid")}];
  assert.equal(recheck(first,contrary).length,0);
  assert.deepEqual(recheck(first,[...contrary,right]),[right]);
  const stale = encodeURIComponent(first.behaviorHints.filename.replace("Crew","Other"));
  assert.equal(recheck(cachedTorbox(1,{inner:stale}),[right]),null);
  assert.equal(preloadEpisodeFile(right,[]),false);
});

test("cached TorBox keeps consistent names and independent legacy selectors", () => {
  for (const group of ["edition",undefined]) for (const legacy of ["null","0",undefined]) {
    const first = cachedTorbox(1,{group,inner:legacy});
    const next = cachedTorbox(2,{group,inner:legacy});
    assert.deepEqual(recheck(first,[next]),[next]);
    assert.equal(preloadEpisodeFile(next,[]),false);
  }
});

test("choice review holds private, encoded and ambiguous provider actions until actual playback", () => {
  for (const folder of ["eyJhIjoxfQ/files/v2","a%2Fb/files","resolve/realdebrid","nzb/play","v0/store/link",packHash + "/123"]) {
    assert.equal(preloadEpisodeFile(chapterFile(2,chapterName(2),folder + "/" + chapterName(2)),[]),false,folder);
  }
});

for (const own of ["api/v1/proxy/e.data.sign","api/v1/debrid/playback/cfg/-/data"]) {
  for (const outside of ["resolve/realdebrid/cfg/" + packHash + "/null/0","cdn","v0/store/link/k","nzb/play/k"]) {
    for (const reverse of [false,true]) test("choice review accepts a named passthrough member (" +
        own + ", " + outside.slice(0,10) + ", reverse=" + reverse + ")", () => {
      const file = (folder,n,name=chapterName(n)) => chapterFile(n,name,folder + "/" + name);
      const a = reverse ? outside : own, b = reverse ? own : outside;
      const first = file(a,1), right = file(b,2);
      if (outside !== "cdn") assert.equal(preloadEpisodeFile(file(outside,2),[]),false);
      const unsafe = [file(b,3),file(b,2,chapterName(2).replace("Crew","Other")),
        file(b,2,chapterName(2).replace("WEB-DL","WEBRip")), { ...right,url:right.url+"?url=https://other.invalid" },
        { ...right,url:right.url.replace("media.invalid","127.0.0.1") }];
      assert.deepEqual(recheck(first,[...unsafe,right]),[right]);
      assert.deepEqual(recheck(first,unsafe),[]);
    });
  }
}
test("uncredited upload needs the same service, namespace, file and route", () => {
  function upload(n, letter, ending = "WEB-DL") {
    const id = letter.repeat(40), file = "Harbour.S01E0" + n + ".1080p." + ending + ".mkv";
    const row = chapterFile(n,file,"cfg/playback/" + id + "/1/null/null/" + file);
    row.behaviorHints.bingeGroup = "comet|" + id;
    return row;
  }
  const first = upload(1,"a"), right = upload(2,"b"), another = upload(2,"c");
  const at = (word,replacement) => ({...another,url:another.url.replace(word,replacement)});
  const regroup = group => ({...another,behaviorHints:{...another.behaviorHints,bingeGroup:group}});
  const wrong = [first,upload(3,"c"),upload(2,"c","WEBRip"),upload(2,"c","WEB-DL.AMZN"),upload(2,"c","WEB-DL-Other"),
    upload(2,"c","WEB-DL.French"),at("media.invalid","other.invalid"),at("/cfg/","/cfg2/"),at("c".repeat(40),"f".repeat(40)),
    at("Harbour","Foreign"),at(".mkv",".French.mkv"),at("S01E02","S02E02"),at("1080p","720p"),
    regroup("other|" + "c".repeat(40)),regroup(""),regroup("comet|short"),
    {...another,name:"[TB+] 1080p"},{...another,name:"[RD] 1080p"},{...another,name:"1080p"},
    {...another,behaviorHints:{...another.behaviorHints,notWebReady:true}}];
  assert.deepEqual(recheck(first,wrong),[]);
  assert.deepEqual(recheck(first,[...wrong,right]),[right]);
  assert.deepEqual(recheck(first,[right],{previous:[first,right]}),[]);
  for (const ending of ["WEB-DL.AMZN","WEB-DL.English","WEB-DL.DDP5.1"]) {
    const match = upload(2,"d",ending);
    assert.deepEqual(recheck(upload(1,"a",ending),[right,match]),[match,...(ending === "WEB-DL.English" ? [right] : [])]);
  }
  assert.deepEqual(recheck(upload(1,"a","WEB-DL-Crew"),[right]),[]);
  const bare = row => ({...row,name:"1080p"});
  assert.deepEqual(recheck(bare(first),[bare(right)]),[]);
});

for (const shape of ["short hex","32 hex","40 hex","bare","filename"]) {
  test("a per-file group uses verified release and numbering (" + shape + ")", () => {
    const file = (n, name = chapterName(n), provider = "service") => {
      const row = chapterFile(n,name);
      const width = shape === "short hex" ? 4 : shape === "32 hex" ? 32 : 40;
      const id = shape === "filename" ? name : String(n).repeat(width);
      row.behaviorHints.bingeGroup = shape === "bare" ? id : provider + "|" + id;
      return row;
    };
    const first = file(1), right = file(2);
    const wrong = [file(3), ...["Other","Crew"].flatMap(team => ["AV1","HEVC.Extended","HEVC.DV"].map(
      variant => file(2,chapterName(2).replace("HEVC-Crew",variant + "-" + team))))];
    wrong.push(file(2,chapterName(2).replace("Crew","Other")),file(2,chapterName(2).replace("HEVC-Crew.mkv","HEVC.Atmos-Crew.mp4")));
    if (shape !== "bare") wrong.push(file(2,chapterName(2).replace("HEVC","HEVC.Atmos"),"other"));
    assert.deepEqual(recheck(first,wrong,{title:"Harbour"}),[]);
    assert.deepEqual(recheck(first,[right],{title:"Harbour"}),[right]);
    const atmos = file(2,chapterName(2).replace("HEVC","HEVC.Atmos"));
    assert.deepEqual(recheck(first,[atmos],{title:"Harbour"}),[atmos]);
    const replayed = file(2);
    replayed.url = first.url;
    assert.deepEqual(recheck(first,[replayed],{title:"Harbour"}),[]);
  });
}
test("a name or group-like word is not an upload identifier", () => {
  const pair = [chapterFile(1),chapterFile(2)];
  for (const [first,other] of [["service|main","service|free"],["service|four","service|1234"],
      ["service|1111","other|2222"],["service|1111","service|22222"],
      ["service|Harbour.mp4","service|Harbour2.mp4"]]) {
    pair[0].behaviorHints.bingeGroup = first;
    pair[1].behaviorHints.bingeGroup = other;
    assert.deepEqual(recheck(pair[0],[pair[1]],{title:"Harbour"}),[]);
  }
});

test("uncredited upload prefers an unchanged technical ending before an added language", () => {
  const file = (n,token,tag) => {
    const name = "Harbour.S01E0" + n + ".1080p.WEB-DL." + tag + "HEVC.mkv";
    const result = chapterFile(n,name);
    result.behaviorHints.bingeGroup = "comet|" + token.repeat(40);
    return result;
  };
  const first = file(1,"a",""), exact = file(2,"b",""), english = file(2,"c","English.");
  assert.deepEqual(recheck(first,[english,exact]),[exact,english]);
});

for (const language of ["MULTi","DUAL","English","French"]) {
  test("rotating upload verifies the audio label immediately before the team (" + language + ")", () => {
    const make = (n,tag,team = "FLUX") => {
      const file = "Example.S01E0" + n + ".1080p.WEB-DL.DDP5.1.H.264" + (tag ? "." + tag : "") + "-" + team + ".mkv";
      const row = chapterFile(n,file,"d/" + n + "/" + file);
      row.behaviorHints.bingeGroup = "comet|" + String(n).repeat(40);
      return row;
    };
    const plain = make(2,""), labelled = make(2,language), foreign = make(2,"French");
    const bad = [make(3,language),make(2,language,"Other"),make(2,"Extended")];
    assert.deepEqual(recheck(make(1,""),[...bad,labelled]),[labelled]);
    assert.deepEqual(recheck(make(1,language),[...bad,plain]),[plain]);
    if (language !== "French") assert.deepEqual(recheck(make(1,""),[foreign,labelled]),[labelled,foreign]);
  });
}

for (const prefix of ["torrentio","comet|torbox"]) {
  test("choice review keeps a language variant on a per-file release last (" + prefix + ")", () => {
    const make = (n,language,team="Crew",grade="WEB-DL",height="1080p") => {
      const file = "Harbour.S01E0" + n + "." + height + "." + grade + "." + (language ? language + "." : "") + "HEVC-" + team + ".mkv";
      const row = chapterFile(n,file);
      row.behaviorHints.bingeGroup = prefix + "|" + (n === 1 ? "a" : "b").repeat(40);
      return row;
    };
    const first = make(1,"English"), french = make(2,"French"), unknown = make(2,""), right = make(2,"English");
    const mixed = make(2,"MULTi");
    assert.deepEqual(recheck(first,[french,mixed,right]),[right,mixed,french]);
    const wrong = [make(3,"French"),make(2,"French","Other"),make(2,"French","Crew","Remux"),
      make(2,"French","Crew","WEB-DL","720p"),{ ...french, name:"[AD+] 1080p" }];
    assert.deepEqual(recheck(first,[...wrong,french,unknown,right]),[right,unknown,french]);
    assert.deepEqual(recheck(first,wrong),[]);
  });
}
for (const label of ["Hungarian","Ukrainian","Danish","Greek","Romanian","Thai","Tamil","CZ"]) {
  test("My audio distinguishes a named file track from subtitles and multilingual files (" + label + ")", () => {
    const make = tag => chapterFile(2,chapterName(2).replace("HEVC",tag + ".HEVC"));
    const foreign = make(label), unknown = chapterFile(2), mixed = make("MULTi." + label);
    const subs = [make(label + ".Subs"),make("Subs." + label),make("Subtitles." + label)];
    const rows = [foreign,mixed,...subs,unknown];
    const [allowed] = applyStreamFilters([{ transportUrl:"a",addonName:"A",streams:rows }],
      { hideWords:"", requireWords:"", safetyFilter:"off", preferredAudioOnly:true, audioLang:"en" });
    assert.deepEqual(allowed?.streams,rows.slice(1));
    assert.deepEqual(recheck(chapterFile(1),[foreign,unknown]),[unknown,foreign]);
    for (const subtitle of subs) assert.deepEqual(recheck(chapterFile(1),[subtitle,foreign]),[subtitle,foreign]);
  });
}
for (const shape of ["named","bare","numbered","episode only"]) for (const word of ["French","VFF","Français","German","🇫🇷","Czech","🇮🇹"]) {
  test("choice review gives the actual member's audio priority over the heading (" + word + ", " + shape + ")", () => {
    const filename = n => chapterName(n).replace("Harbour.S01E0" + n,shape === "bare" ? "S01E0" + n :
      shape === "numbered" ? "0" + n + " - Lost Souls" : shape === "episode only" ? "E0" + n : "Harbour.S01E0" + n);
    const first = chapterFile(1,filename(1)), unknown = chapterFile(2,filename(2));
    const labelled = language => ({ ...chapterFile(2,filename(2).replace("HEVC",language + ".HEVC")), name:"1080p English" });
    const foreign = labelled(word), mixed = labelled("MULTi." + word);
    const from = chapter(1), next = chapter(2);
    const select = (rows,allow) => {
      const source = episodeSource([{transportUrl:"a",streams:[first]}],first,"en",from,next,
        {width:1920,height:1080,language:"en"},null,"next","Harbour","tt7",allow);
      return episodeSiblings([group("a",...rows)],source,next,0,[],EMPTY_RELEASES,"");
    };
    assert.deepEqual(select([foreign,unknown],true),[unknown,foreign]);
    assert.deepEqual(select([foreign],true),[foreign]);
    assert.deepEqual(select([foreign],false),[]);
    assert.deepEqual(select([foreign,mixed],false),[mixed]);
    // A service badge can change only on a proven named member. The
    // actual foreign track is still last, and never beats an explicit filter.
    const changed = {...foreign,name:"[AD+] 1080p English"};
    const allowed = shape === "named" ? [changed] : [];
    assert.deepEqual(select([changed],true),allowed);
    assert.deepEqual(select([changed,unknown],true),[unknown,...allowed]);
    assert.deepEqual(select([changed],false),[]);
    assert.deepEqual(select([{...foreign,url:foreign.url.replace("media.invalid","other.invalid")}],true),[]);
  });
}
const releaseFile = (name, coordinate, tag = "") => {
  const file = name + "." + coordinate + "." + tag + "1080p.WEB-DL.HEVC-Crew.mkv";
  return chapterFile(1,file);
};
for (const [wrong,correct] of [["The Office UK S01 COMPLETE","The Office US S01 COMPLETE"],
  ["The Office (UK) (2001) S01","The Office (US) (2005) S01"],["Other Show S01","The Office S01"],
  ["The Office UK S01 E01-E08","The Office US S01 E01-E08"]]) {
  test("owner selection binds the catalogue edition above a shortened member (" + wrong + ")", () => {
    const title = "The Office (US)", first = releaseFile("The.Office","S01E01");
    const file = (heading,key) => {
      const row = releaseFile("The.Office","S01E02");
      row.url = row.url.replace("invalid/", "invalid/" + key + "/");
      row.description = heading + "\n" + row.behaviorHints.filename;
      return row;
    };
    const right = file(correct,"right"), other = file(wrong,"wrong");
    const fallback = wrong === "Other Show S01" ? [other] : [];
    assert.deepEqual(recheck(first,[other,right],{title}),[right,...fallback]);
    assert.deepEqual(recheck(first,[other],{title}),fallback);
  });
}
for (const mark of ["S01.E02.03","S01_E02_03","S01.E02~E04","S01.E02,E03","S01 E02 (E03)","S01 E02 03","S01E02.03"]) {
  test("owner selection refuses double members (" + mark + ")", () => {
    const first = chapterFile(1), wrong = releaseFile("Harbour",mark), right = chapterFile(2);
    assert.deepEqual(recheck(first,[wrong,right]),[right]);
    assert.deepEqual(recheck(first,[wrong]),[]);
  });
}
for (const [before,after] of [["Regraded","AI.Upscaled"],["AI.Upscaled","Regraded"],["Upscaled","AI.Enhanced"]]) {
  test("owner selection keeps the watched processing (" + before + ")", () => {
    const file = (n,kind) => chapterFile(n,chapterName(n).replace("HEVC",kind + ".HEVC"));
    const first = file(1,before), right = file(2,before), wrong = file(2,after);
    assert.deepEqual(recheck(first,[wrong,right]),[right]);
    assert.deepEqual(recheck(first,[wrong]),[]);
  });
}
test("owner selection never replaces an explicit year on a rotating release", () => {
  const file = (n,name) => {
    const row = releaseFile(name,"S01E0" + n);
    row.behaviorHints.bingeGroup = "comet|" + String(n).repeat(40);
    return row;
  };
  const first = file(1,"Harbour.2004"), wrong = file(2,"Harbour.1978"), right = file(2,"Harbour.2004");
  assert.deepEqual(recheck(first,[wrong,right]),[right]);
  assert.deepEqual(recheck(first,[wrong]),[]);
  const short = file(2,"Harbour");
  assert.deepEqual(recheck(first,[short]),[short]);
  assert.deepEqual(recheck(file(1,"Harbour"),[right]),[right]);
});
for (const folder of ["Harbour S01 E01-E08 1080p","S01 E01-08","(2024) S01 EP01-08","Harbour.S01.E01-E08.",
  "Harbour S01 E01 to E08","Harbour S01-E01-E08","S01 (E01-E08)","Harbour S01 (E01-E08) 1080p","S01E01-E08"]) {
  test("owner selection verifies the exact episode beneath a pack (" + folder + ")", () => {
    const file = (n,heading) => chapterFile(n,chapterName(n),encodeURIComponent(heading) + "/" + chapterName(n));
    const first = file(1,folder), right = file(2,folder);
    const others = ["Other S01 E01-E08","Harbour S02 E01-E08","S01 E03-08","S01 E02-03",
      "S01 E01-08-11","S01 E01-08 720p"].map(name => file(2,name));
    assert.deepEqual(recheck(first,[...others,file(3,folder),right]),[right]);
    assert.deepEqual(recheck(first,others),[]);
    const printed = { ...chapterFile(2),description:folder + "\n" + chapterName(2) };
    assert.deepEqual(recheck(first,[printed]),[printed]);
    const hinted = { ...right,behaviorHints:{ ...right.behaviorHints,filename:folder + "/" + chapterName(2) } };
    assert.deepEqual(recheck(first,[hinted]),[hinted]);
  });
}
test("owner selection ranks the matching unreadable suffix above a different team and below the full episode if supplemental", () => {
  const file = (n,team,extra="") => chapterFile(n,chapterName(n).replace("Crew",team + "[EZTVx.to]")
    .replace("1080p",extra + "1080p"));
  const first = file(1,"ETHEL"), right = file(2,"ETHEL"), other = { ...file(2,"Other"),description:"English" };
  assert.equal(recheck(first,[other,right])[0],right);
  for (const extra of ["Recap.","Behind.the.Scenes."]) {
    assert.equal(recheck(first,[file(2,"ETHEL",extra),other])[0],other);
    assert.equal(recheck(chapterFile(1),[releaseFile("Harbour","S01E02",extra),other])[0],other);
  }
});
for (const route of ["direct","peer"]) {
  test("owner selection binds the episode heading on " + route + " files", () => {
    const from = chapter(1), next = chapter(2), title = "The Office (US)";
    const file = n => {
      const filename = "The.Office.S01E0" + n + ".2160p.WEB-DL.x264-Crew.mp4";
      const row = { name:route === "peer" ? "[P2P] 2160p" : "Torrentio 2160p",
        behaviorHints:{filename,bingeGroup:route === "peer" ? "edition" : "torrentio|" + String(n).repeat(40)} };
      if (route === "peer") Object.assign(row,{infoHash:packHash,fileIdx:n});
      else row.url = "https://media.invalid/files/" + filename;
      return row;
    };
    const first = file(1), right = file(2);
    const listing = [{ transportUrl:"a", addonName:"Installed", streams:[first] }];
    const proof = route === "peer" ? peerEpisodeSource(listing,first,first.behaviorHints.filename,"en",from,next,"next",true,"en",title) :
      coldSource(listing,first,"en",from,next,null,{ width:3840,height:2160 },true,title);
    const accepts = (row,path) => route === "peer" ? !!proof?.member(row,next,path) : proof?.accepts(row);
    assert.equal(accepts(right),true);
    const fileName = right.behaviorHints.filename;
    const bonus = fileName.replace("2160p","Behind.the.Scenes.2160p");
    const clip = { ...right, behaviorHints:{ ...right.behaviorHints, filename:bonus } };
    if (right.url) clip.url = right.url.replace(fileName,bonus);
    assert.equal(accepts(clip),false);
    for (const field of ["title","description"]) {
      for (const separator of [" ","\n","\r\n"]) {
        assert.equal(accepts({...right,[field]:"The Office S01E02" + separator + "Behind the Scenes"}),false);
      }
    }
    if (route === "peer") assert.equal(accepts(right,bonus),false);
    const heading = prefix => ({...right,description:prefix + " S01 E01-E08\n" + fileName});
    assert.equal(accepts(heading("The Office US")),true);
    assert.equal(accepts(heading("The Office UK")),false);
    if (route === "peer") {
      assert.equal(accepts(right,"The Office US S01 E01-E08/" + fileName),true);
      assert.equal(accepts(right,"The Office UK S01 E01-E08/" + fileName),false);
      assert.equal(accepts(right,"The Office Season 2/" + fileName),false);
      assert.equal(accepts(right,fileName.replace("WEB-DL","WEB-DL.Regraded")),false);
    }
  });
}
for (const [before,other] of [[1.4,1.36],[0.3,0.34],[1.4,14],[1.4,0],[1.4,100_000]]) {
  test("owner selection orders duplicate links by previous episode size (" + before + " versus " + other + " GB)", () => {
    const file = (n,key,size) => {
      const row = chapterFile(n,chapterName(n),key + "/" + chapterName(n));
      if (size) row.behaviorHints.videoSize = Math.round(size * 1e9);
      return row;
    };
    const first = file(1,"before",before), near = file(2,"near",before), far = file(2,"far",other);
    for (const rows of [[far,near],[near,far]]) assert.deepEqual(recheck(first,rows),[near,far]);
    assert.deepEqual(recheck(first,[far]),[far]);
    far.description = "English";
    assert.deepEqual(recheck(first,[far,near]),[far,near],"size cannot replace a better audio match");
    delete far.description;
    near.behaviorHints.videoHash = first.behaviorHints.videoHash = "b".repeat(16);
    assert.deepEqual(recheck(first,[near,far]),[far],"size cannot excuse replaying the same hash");
  });
}
for (const [before,near,other] of [
  [1_400_000_000,"1.4 GB","1.36 GB"], [1_400_000_000,"1400 MB",1_360_000_000],
  ["1.4 GB",1_400_000_000,"1.36 GB"], ["1.4 GB","1.4 GB","1.36 GiB"],
  [1_073_741_824,"1024 MiB","1 GB"], [1_048_576_000,"1000 MiB","1 GiB"],
]) {
  test("owner selection measures duplicate sizes in matching units (" + [before,near,other].join(", ") + ")", () => {
    const entry = (n,size,key) => {
      const row = chapterFile(n,chapterName(n),key + "/" + chapterName(n));
      if (typeof size === "string") row.description = size;
      else row.behaviorHints.videoSize = size;
      return row;
    };
    const first = entry(1,before,"first"), right = entry(2,near,"right"), far = entry(2,other,"far");
    for (const rows of [[far,right],[right,far]]) assert.deepEqual(recheck(first,rows),[right,far]);
  });
}
test("owner selection checks country claims against the watched edition when the catalogue omits it", () => {
  const named = "The Office", first = releaseFile("The.Office","S01E01");
  const next = country => ({ ...releaseFile("The.Office","S01E02"),description:"The Office " + country + " S01 COMPLETE 1080p" });
  const uk = next("UK"), us = next("US");
  assert.deepEqual(recheck(first,[uk],{title:named}),[]);
  first.description = "The Office US S01 COMPLETE 1080p";
  assert.deepEqual(recheck(first,[uk,us],{title:named}),[us]);
  assert.deepEqual(recheck(first,[uk],{title:named}),[]);
  first.description = "The Office UK S01 COMPLETE 1080p";
  assert.deepEqual(recheck(first,[us,uk],{title:named}),[uk]);
});
test("owner selection checks the full bounds of a split or parenthesized season folder", () => {
  const file = (n,heading) => chapterFile(n,chapterName(n),encodeURIComponent(heading) + "/" + chapterName(n));
  for (const heading of ["Harbour S01 EP (01-08)","Harbour S01 E01-E04 + E05-E08"]) {
    const first = file(1,heading), last = file(8,heading);
    assert.deepEqual(recheck(first,[file(2,heading)]),[file(2,heading)]);
    assert.deepEqual(recheck(file(7,heading),[last],{from:chapter(7),next:chapter(8)}),[last]);
    assert.deepEqual(recheck(last,[file(9,heading)],{from:chapter(8),next:chapter(9)}),[]);
  }
  for (const extra of [" + E02-E08"," + E05-E08/03"," + S02 E05-E08"," + E05-E02"]) {
    assert.deepEqual(recheck(chapterFile(1),[file(2,"Harbour S01 E01-E04" + extra)]),[]);
  }
  const repeated = releaseFile("Harbour Season 1","S01 E02");
  assert.deepEqual(recheck(chapterFile(1),[repeated]),[repeated]);
  assert.deepEqual(recheck(chapterFile(1),[releaseFile("Harbour Season 2","S01 E02")]),[]);
});
for (const [name,short] of [["The.Office.US","The.Office"],["Star.Wars.Andor","Andor"],["Doctor.Who.2005","Doctor.Who"]]) {
  test("selection parity prefers the fully witnessed title and retains that member after a short name (" + name + ")", () => {
    const first = releaseFile(name,"S01E01"), right = releaseFile(name,"S01E02"), alternate = releaseFile(short,"S01E02");
    alternate.description = "English";
    assert.equal(recheck(first,[alternate,right])?.[0],right);
    alternate.title = "Wrong.Show.S01E02";
    assert.deepEqual(recheck(first,[alternate,right]),[right]);
  });
}
for (const heading of ["Breaking Bad Complete Series S01-S05 1080p", "Complete Season 2", "Trailer Park Boys",
  "Trailer Park Boys Season 2", "Trailer Park Boys S02 COMPLETE PACK",
  "www.Site.org - Breaking Bad S02 1080p", "Breaking Bad S01 to S05 Complete Pack 1080p",
  "Breaking Bad Complete Series Season 1-5 1080p", "Trailer Park Boys S02 1080p"]) {
  test("selection parity keeps pack headings distinct from the listed episode (" + heading + ")", () => {
    const title = heading.startsWith("Trailer") ? "Trailer.Park.Boys" : "Breaking.Bad";
    const first = releaseFile(title,"S02E01"), right = releaseFile(title,"S02E02"), wrong = releaseFile(title,"S02E03");
    const options = { from:chapter(1,2), next:chapter(2,2) };
    for (const field of ["title","description"]) {
      for (const row of [first,right,wrong]) row[field] = heading;
      assert.deepEqual(recheck(first,[wrong,right], options),[right]);
      right[field] += "\n📁 " + right.behaviorHints.filename;
      assert.deepEqual(recheck(first,[wrong,right], options),[right]);
      right[field] += "\nOther.Show.S02E02.1080p";
      assert.deepEqual(recheck(first,[right], options),[]);
      for (const row of [first,right,wrong]) delete row[field];
    }
  });
}
for (const route of ["peer","direct","Usenet"]) {
  test("episode packs require a verified file at each fallback (" + route + ")", () => {
    const from = chapter(1), next = chapter(2);
    const make = n => {
      const file = "Harbour.S01E0" + n + ".2160p.WEB-DL.x264-Crew.mp4";
      const pack = "Harbour S01 E01-E10 2160p";
      const item = { name:route === "peer" ? "[P2P] 2160p" : route === "direct" ? "Torrentio 2160p" : "Easynews 2160p",
        description:[pack,file,"3 GB"].join("\n"), behaviorHints:{ filename:file, videoSize:3_000_000_000,
          bingeGroup:route === "direct" ? "torrentio|" + String(n).repeat(40) : "watched" } };
      if (route === "peer") Object.assign(item,{infoHash:packHash,fileIdx:n});
      else item.url = "https://media.invalid/files/" + file;
      return item;
    };
    const first = make(1), second = make(2);
    const listing = [{ transportUrl:"a", addonName:"Installed", streams:[first] }];
    const proof = route === "peer" ? peerEpisodeSource(listing,first,first.behaviorHints.filename,"en",from,next,"next") :
      coldSource(listing,first,"en",from,next,null,{ width:3840,height:2160 },true,"Harbour");
    const accepts = row => route === "peer" ? !!proof?.member(row,next,row.behaviorHints.filename) : proof?.accepts(row);
    assert.equal(accepts(second),true);
    assert.equal(accepts(make(3)),false);
    for (const replacement of ["Harbour S01E05-E10", "Other.Show S01E01-E10","Harbour S02E01-E10",
      "Harbour S01E01-S02E10","Harbour S01E01-E10\nHarbour.S01E03.2160p.mp4"]) {
      assert.equal(accepts({...second,description:second.description.replace("Harbour S01 E01-E10",replacement)}),false,replacement);
    }
    if (route === "direct") {
      for (const extra of ["4 GB","[RD+] 2160p","P2P","720p.WEB-DL","2160p.BluRay.REMUX"]) {
        assert.equal(accepts({...second,description:second.description.replace("3 GB",extra)}),false,extra);
      }
      assert.equal(accepts({...second,description:second.behaviorHints.filename + "\n3 GB"}),false);
    }
  });
}
test("episode packs keep a range, a secondary member or an unproved file out", () => {
  const before = chapterFile(1), right = chapterFile(2);
  const heading = "Harbour S01 E01-E10";
  const alternative = file => ({ ...chapterFile(2,file),description:heading });
  const member = chapterName(2);
  for (const wrong of ["S01E02-03","S01E02 - 3","S01 E02-E10","S01.E02-E10","S01EP02-EP10",
    "S01E02-S01E10","S02E02","S01E03"]) {
    const bad = member.replace("S01E02",wrong);
    assert.deepEqual(recheck(before,[alternative(bad)]),[],wrong);
    assert.deepEqual(recheck(before,[{...right,description:[heading,member,bad].join("\n")}]),[],wrong);
  }
  assert.deepEqual(recheck(before,[alternative("video.mp4")]),[]);
  const bare = alternative("Harbour.S01E02");
  assert.deepEqual(recheck(before,[bare]),[bare]);
  assert.equal(preloadEpisodeFile(bare,[]),false);
  for (const extra of ["/03"," / 03","-11","/E03","-S02E10"," + 11"]) {
    assert.deepEqual(recheck(before,[{...right,description:heading + extra}]),[],extra);
  }
  for (const suffix of [" / 3 GB"," / 1080p"," / HEVC"," / 5.1 AAC"," / 7.1.4 Atmos"," / 10-bit",
    " / 23.976fps"," / 25 fps"," / 89 seeders"," / 2500 kbps"," - 3.2 GB"]) {
    for (const title of [heading,"Harbour S01E02"]) {
      const row = {...right,description:title + suffix};
      assert.deepEqual(recheck(before,[row]),[row],suffix);
    }
  }
  assert.deepEqual(recheck(before,[{...right,description:member.replace("E02","E02/03")}]),[]);
  for (const bad of ["Harbour S01E02-03","Harbour S01E02 - 3",heading + " 720p",heading + "\nHarbour S01 E05-E10",
    heading + "\nHarbour.S01E03",heading + "\nOther.Show.S01E02"]) {
    assert.deepEqual(recheck(before,[{ ...right,description:bad }]),[],bad);
  }
  const copy = { ...right,title:[member,heading,"👤 120 💾 3 GB ⚙️ Tracker"].join("\n") };
  assert.deepEqual(recheck(before,[copy]),[copy]);
});
test("selection parity does not erase a pack's conflicting media or another show", () => {
  for (const heading of ["Harbour Complete Series S01-S05 720p", "Harbour S01-S05 1080p Czech Audio Only",
    "Harbour Complete Series S01-S05 1080p Other.Show.S01E02", "Another.Harbour.S01E02", "Harbour.S01E02-03"]) {
    const next = chapterFile(2);
    next.description = heading;
    assert.deepEqual(recheck(chapterFile(1),[next]),heading.includes("Czech") ? [next] : [],heading);
  }
});
for (const name of ["1923", "Space.1999", "Doctor Who (2005)", "The Flash (2014)", "The.Office.US.2005", "SWAT.2017"]) {
  test("selection parity preserves a series name containing a year (" + name + ")", () => {
    const first = releaseFile(name,"S01E01"), right = releaseFile(name,"S01E02");
    const other = releaseFile(name.replace(/\d{4}/,"1963"),"S01E02");
    other.description = "English";
    assert.deepEqual(recheck(first,[other,right]),[right]);
    right.description = "Another.Title.S01E02";
    assert.deepEqual(recheck(first,[right]),[]);
  });
}
for (const pattern of ["S01.E0#", "S01_E0#", "S01EP0#", "S01 E0#", "S01E0#v2", "S01Ep0#v3"]) {
  test("selection parity binds versioned and spaced coordinates to their own series (" + pattern + ")", () => {
    const make = (n, title = "Harbour") => releaseFile(title,pattern.replace("#", n));
    const right = make(2);
    assert.deepEqual(recheck(make(1), [make(3),make(2,"Unknown"),right]),[right]);
    assert.deepEqual(recheck(make(1), [make(3),make(2,"Unknown")]),[]);
  });
}
for (const separator of [".","-","_"]) {
  test("selection parity requires each catalogue air date (" + separator + ")", () => {
    const date = day => "2026-04-" + day;
    const release = day => releaseFile("Daily.Show", date(day).replaceAll("-",separator));
    const first = release(12), right = release(19);
    const from = { ...chapter(1), released:date(12) + "T00:00:00Z" }, next = { ...chapter(2), released:date(19) };
    noteEpisodeNumbers("tt7",[from,next],[from,next]);
    assert.deepEqual(recheck(first, [release(13),release(12),right], {from,next}), [right]);
    assert.deepEqual(recheck(first, [release(13)], {from,next}), []);
    assert.equal(recheck(first,[release(13)],{from})?.length ?? 0,0);
  });
}
for (const [label, patch] of Object.entries({
  title:{title:"P2P"}, description:{description:"P2P"}, badge:{name:"[RD+] 1080p (P2P)"},
  newline:{description:"3 GB\n p2p "}, transport:{title:"Transport: P2P"}, source:{sources:["dht:" + packHash]},
  index:{fileIdx:0}, hash:{infoHash:packHash}, offer:{description:"P2P", infoHash:packHash, fileIdx:1},
})) {
  test("episode safeguards stop peer " + label + " before reading or transferring a file", () => {
    const first = chapterFile(1), second = Object.assign(chapterFile(2),patch), good = chapterFile(2);
    assert.equal(preloadEpisodeFile(second,[]),false);
    assert.deepEqual(recheck(first,[second]),[]);
    assert.deepEqual(recheck(first,[second,good]),[good]);
    first.name += " English";
    second.name += " English";
    const anchor = reanchor(sourceAnchor([{transportUrl:"a", streams:[first]}],first,"en",chapter(1)),1920,1080);
    assert.ok(anchor);
    assert.deepEqual(admittedGroups([group("a",second)],anchor,EMPTY_RELEASES,undefined,chapter(2)),[]);
  });
}
test("episode safeguards keep cached links and team names separate from peer offers", () => {
  for (const kind of ["team","cached size","resolved"]) {
    const make = n => {
      const file = kind === "team" ? chapterName(n).replace("-Crew","-P2P") : chapterName(n);
      const item = chapterFile(n,file);
      item.description = kind === "team" ? file : "P2P 3 GB";
      if (kind === "resolved") Object.assign(item,{infoHash:packHash,fileIdx:n});
      return item;
    };
    const first = make(1), right = make(2);
    assert.deepEqual(recheck(first,[right]),[right],kind);
    assert.equal(preloadEpisodeFile(right,[]),kind !== "resolved",kind);
  }
});
test("episode safeguards never renew a cached file through a peer offer", () => {
  const first = { ...chapterFile(1), name:"[RD+] 1080p English", infoHash:packHash, fileIdx:0 };
  const next = { ...first, url:first.url + "?sig=2" }, peer = { ...next, description:"P2P" };
  const anchor = sourceAnchor([{transportUrl:"a", streams:[first]}],first,"en",chapter(1));
  assert.ok(anchor);
  const accepted = admittedGroups([group("a",peer,next)],anchor,EMPTY_RELEASES,first,chapter(1));
  assert.deepEqual(accepted[0]?.streams,[next]);
});
test("episode safeguards require a unique day across the entire original inventory", () => {
  const release = day => releaseFile("Harbour","2026.04." + day);
  const first = release(12), right = release(19);
  const from = {...chapter(1),released:"2026-04-12"}, next = {...chapter(2),released:"2026-04-19"};
  const other = {...chapter(1,2),released:"2026-04-19T12:00:00Z"};
  const allowed = () => recheck(first,[right],{from,next})?.length ?? 0;
  assert.equal(allowed(),0,"no original catalogue");
  noteEpisodeNumbers("tt7",[from,next,other],[from,next]);
  assert.equal(allowed(),0,"partial inventory");
  noteEpisodeNumbers("tt7",[{...from,absoluteNumber:1},{...next,absoluteNumber:1}],[from,next]);
  assert.equal(allowed(),1,"invalid running numbers do not invalidate unique dates");
  noteEpisodeNumbers("tt7",[from,next,other],[from,next,other]);
  assert.equal(allowed(),0,"another season repeats the day");
  assert.equal(recheck(chapterFile(1),[chapterFile(2)],{from,next})?.length,1);
});
for (const line of ["Folder: Harbour S01E0#","Title: Harbour S01E0#","🎬 Harbour S01E0#",
  "📁 Harbour.S01E0#.1080p.WEB-DL.HEVC-Crew.mkv","Harbour - 1x0# - The Storm","File S01E0# 3 GB",
  "🎬 Harbour (2019) S01E0# • The Storm","S01E0# • Harbour","Harbour Season 1 Episode #",
  "Harbour.S01.1080p.WEB-DL / Harbour.S01E0#.1080p.WEB-DL.HEVC-Crew.mkv","WEB-DL - 02 (GB)"]) {
  test("episode safeguards accept an exact member with a listing line " + line, () => {
    const make = (n,claim = line) => ({...chapterFile(n), description:claim.replace("#",n) + "\n3 GB"});
    const first = make(1), next = make(2);
    assert.deepEqual(recheck(first,[next]),[next]);
    if (line.includes("#")) assert.deepEqual(recheck(first,[make(2,line.replace("#","3"))]),[]);
    if (line.includes("Harbour")) assert.deepEqual(recheck(first,[make(2,line.replaceAll("Harbour","Other.Show"))]),[]);
  });
}
test("selection parity does not infer an absolute number from the previous file", () => {
  const make = n => chapterFile(n,"[SubsPlease] Harbour - " + n + " (1080p) [abcd1234].mkv");
  const first = make(13), right = make(21);
  const {from,next} = numberedChapters(13,21);
  assert.deepEqual(recheck(first,[make(14),right],{from,next}),[right]);
  assert.equal(recheck(first,[make(14)],{from:chapter(1,2),next:chapter(2,2)})?.length ?? 0,0);
  assert.equal(recheck(first,[right],{from,next:{...next,id:"tt8:21"}})?.length ?? 0,0);
  assert.equal(recheck(first,[right],numberedChapters(13,13))?.length ?? 0,0);
  const other = chapter(2,2);
  noteEpisodeNumbers("tt7",[{...other,absoluteNumber:21,absolute_number:14}],[other]);
  assert.deepEqual(recheck(first,[right],{from,next:other}),[]);
  assert.deepEqual(Object.keys(from),["id","season","episode"]);
});
for (const header of ["Accept","Cookie","Referer","Authorization"]) {
  test("selection parity leaves custom " + header + " to manual playback", () => {
    const first = chapterFile(1), second = chapterFile(2);
    second.behaviorHints.proxyHeaders = { request:{ [header]:"private" } };
    assert.deepEqual(recheck(first,[second]),[]);
    assert.equal(preloadEpisodeFile(second,[]),false);
    first.behaviorHints.proxyHeaders = { request:{ [header]:"private" } };
    assert.equal(recheck(first,[second])?.length ?? 0,0);
  });
}
test("selection parity keeps escaped and malformed proxy routes out of ordinary playback", () => {
  const next = namedProxy(2,true);
  for (const replacement of ["/%70roxy/stream/", "/proxy/%73tream/", "/PROXY/stream/", "/proxy/stream/extra/"]) {
    const changed = { ...next,url:next.url.replace("/proxy/stream/",replacement) };
    assert.deepEqual(recheck(chapterFile(1),[changed]),[]);
    assert.equal(preloadEpisodeFile(changed,[]),false);
  }
});
function namedProxy(n, configured = false) {
  const file = chapterName(n);
  const item = chapterFile(n);
  item.url = "https://proxy.invalid:8443/" + (configured ? "opaque/" : "") + "proxy/stream/" + file +
    (configured ? "" : "?d=" + encodeURIComponent("https://media.invalid/f/" + file));
  return item;
}
for (const configured of [true,false]) {
  test("selection parity requires the same proxy route, destination and exact leaf (" + configured + ")", () => {
    const first = namedProxy(1, configured), right = namedProxy(2, configured);
    const changed = url => ({ ...right, url });
    const control = [namedProxy(3, configured), changed(right.url.replace("proxy.invalid","other.invalid")),
      changed(right.url.replace("8443","8444")), changed(right.url.replace("proxy/stream","proxy/download")),
      changed(right.url.replace("S01E02","S01E03")), changed(right.url.replace("https:","http:")),
      changed(right.url + (configured ? "?" : "&") + "url=https://other.invalid")];
    if (configured) control.push(changed(right.url.replace("/opaque/","/changed/")));
    else control.push(...["https://other.invalid/f/" + chapterName(2), "https://media.invalid/f/" + chapterName(3),
      "https://media.invalid/play/" + chapterName(2), "https://127.0.0.1/" + chapterName(2),
      "https://media.invalid/f/" + chapterName(2) + "?token=x"].map(target =>
        changed(right.url.split("?")[0] + "?d=" + encodeURIComponent(target))));
    assert.deepEqual(recheck(first,[...control,right]),[right]);
    assert.deepEqual(recheck(first,control),[]);
    assert.deepEqual(recheck(chapterFile(1),[right]),[]);
    assert.equal(preloadEpisodeFile(right,[]),false);
  });
}
for (const tag of ["AI.Upscaled","Upscaled","Regraded","HDTS","P2P"]) {
  test("selection parity carries an existing release tag without allowing a new transport (" + tag + ")", () => {
    const make = n => {
      const file = chapterName(n).replace(tag === "P2P" ? "Crew" : "HEVC",tag);
      const item = chapterFile(n,file);
      item.description = file;
      return item;
    };
    const right = make(2), bad = make(2);
    bad.url = "https://media.invalid/stream?magnet=" + packHash;
    assert.deepEqual(recheck(make(1),[make(3),bad,right]),[right]);
    if (tag === "HDTS") {
      assert.deepEqual(recheck(chapterFile(1),[right]),[]);
      right.name += " screener";
      assert.deepEqual(recheck(make(1),[right]),[]);
    }
  });
}
for (const label of ["Italian","Spanish","Russian","Czech","CZE","CES"]) {
  test("selection parity prefers heard audio over an incompatible copy with better sound (" + label + ")", () => {
    const source = chapterFile(1), explicit = chapterFile(2), unknown = chapterFile(2), other = chapterFile(2);
    explicit.description = "Audio: English";
    other.description = "Audio: " + label + " Atmos TrueHD 7.1";
    for (const [i,item] of [source, explicit,unknown,other].entries()) item.url = "https://media.invalid/dl?id=copy" + i;
    assert.deepEqual(recheck(source,[other,unknown,explicit]),[explicit,unknown,other]);
    assert.deepEqual(recheck(source,[other]),[other]);
  });
}
for (const claim of ["Audio: Director Commentary only","Audio: English commentary only","Audio description only",
  "Descriptive Audio Only","Only French commentary","Only English audio description","French Dub - commentary track only"]) {
  test("auxiliary tracks are not a last-resort main language (" + claim + ")", () => {
    assert.deepEqual(recheck(chapterFile(1),[{ ...chapterFile(2), description:claim }]),[]);
  });
}
test("a late heard-language duplicate beats a different-language badge and the nine-file cap", () => {
  const source = chapterFile(1), english = chapterFile(2);
  english.description = "Audio: English";
  const copies = Array.from({length:10},(_,i) => ({...chapterFile(2),description:"French",
    url:"https://media.invalid/" + i + "/" + chapterName(2)}));
  const wrongTeam = chapterFile(2,chapterName(2).replace("Crew","Other"));
  wrongTeam.description = "French";
  const alternate = chapterFile(2,chapterName(2).replace("Crew","Other"));
  alternate.description = "English";
  const unknown = chapterFile(2,chapterName(2),"unknown/" + chapterName(2));
  const mixed = {...chapterFile(2,chapterName(2),"mixed/" + chapterName(2)),description:"Multi"};
  const candidates = recheck(source,[wrongTeam,...copies,{...english,description:"French"},alternate,unknown,mixed,english]);
  assert.equal(candidates.length,9);
  assert.equal(candidates[0],english);
  assert.deepEqual(new Set(candidates.slice(1,3)),new Set([unknown,mixed]));
  assert.equal(candidates[3],alternate);
  assert.ok(candidates.slice(4).every(item => copies.includes(item)));
  assert.deepEqual(recheck(source,[wrongTeam]),[]);
});
test("a fallback with a changed language column keeps the prior language ahead of that column next time", () => {
  const item = (n,language) => {
    const row = chapterFile(n,chapterName(n),(language === "English" ? "A/" : "B/") + chapterName(n));
    row.behaviorHints.bingeGroup = "release|1080p|WEB-DL|" + language;
    return row;
  };
  const first = item(1,"French"), french = item(2,"French"), english = item(2,"English");
  assert.deepEqual(recheck(first,[french,english]),[english,french]);
});
for (const route of ["peer","direct","Usenet"]) {
  test("the same release can use a different main language only as a last resort (" + route + ")", async t => {
    if (route === "peer") {
      const location = globalThis.location;
      globalThis.location = { origin:"https://web.vortx.tv" };
      t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
      globalThis.__TAURI__ = { core:{ invoke:async () => "http://127.0.0.1:11470" } };
      assert.equal(await (await import("./desktop.ts")).primeTorrentServer(),true);
    }
    const from = chapter(1), next = chapter(2);
    const make = (n, audio, team = "Crew") => {
      const file = "Harbour.S01E0" + n + ".2160p.WEB-DL." + audio + ".x264-" + team + ".mp4";
      const item = { name:route === "peer" ? "[P2P] 2160p" : route === "direct" ? "Torrentio 2160p" : "Easynews 2160p",
        description:file, behaviorHints:{ filename:file,videoSize:3_000_000_000,
          bingeGroup:route === "direct" ? "torrentio|" + packHash : "edition" } };
      if (route === "peer") Object.assign(item,{infoHash:packHash,fileIdx:10*n + (audio === "French" ? 1 : 2)});
      else item.url = "https://media.invalid/files/" + file;
      return item;
    };
    const first = make(1,"English"), other = make(2,"French"), preferred = make(2,"English");
    const listing = (...streams) => [{ transportUrl:"a", addonName:"Installed", streams }];
    const proof = allow => route === "peer" ? peerEpisodeSource(listing(first),first,first.behaviorHints.filename,
      "en",from,next,"next",allow) : coldSource(listing(first),first,"en",from,next,null,{ width:3840,height:2160 },allow,"Harbour");
    const select = (allow,...rows) => {
      const source = proof(allow);
      if (!source) return;
      return route === "peer" ? episodeSiblings([group("a",...rows)],source,next,0,[],EMPTY_RELEASES,"")[0] :
        coldPick(listing(...rows),[group("a",...rows)],source,0,[],EMPTY_RELEASES,"");
    };
    assert.equal(select(true,other),other);
    if (route === "direct") {
      assert.equal(select(true,other,preferred),undefined,"duplicate torrent identities stay ambiguous");
      preferred.behaviorHints.bingeGroup = "torrentio|" + "c".repeat(40);
    }
    assert.equal(select(true,other,preferred),preferred);
    assert.equal(select(false,other),undefined);
    assert.equal(select(true,make(3,"French")),undefined);
    assert.equal(select(true,make(2,"French","Another")),undefined);
    assert.equal(select(true,{...other,behaviorHints:{...other.behaviorHints,bingeGroup:"other"}}),undefined);
    if (route === "peer") assert.equal(proof(true).member(other,next,make(3,"French").behaviorHints.filename),undefined);
  });
}
for (const mark of ["S01E02v2","S01.Episode.02","Season.1.Episode.2","S01.E.02","1x02","Part.02","- 02"]) {
  test("numbered bonus uses the same chapter spelling as the admitted file (" + mark + ")", () => {
    const clip = releaseFile("Harbour",mark,"Behind.the.Scenes.");
    const full = chapterFile(2,chapterName(2).replace("-Crew","-Other"));
    clip.description = full.description = "Audio: English";
    assert.deepEqual(recheck(chapterFile(1),[clip,full]),[full]);
    assert.deepEqual(recheck(chapterFile(1),[clip]),[]);
  });
}
test("a bonus heading must identify this chapter, even next to an ordinary filename", () => {
  const file = chapterFile(2), next = chapter(2);
  for (const line of ["Harbour S01E02 Behind the Scenes","Harbour 1x02 [Featurette]","S1 Episode 2 - Deleted Scenes"]) {
    assert.equal(episodeBonus({...file,description:"2160p\n" + line + "\nAudio: English"},next),true,line);
  }
  for (const line of ["Behind the Scenes","Harbour S01E02 includes Behind the Scenes",
    "Harbour S01E03 Behind the Scenes","Harbour S02E02 Behind the Scenes",
    "Harbour S01E02 / S01E03 Behind the Scenes","Harbour S01E01\nHarbour S01E03 Behind the Scenes",
    "Harbour S01E02-E10 Behind the Scenes","Another Show S01E02 Behind the Scenes"]) {
    assert.equal(episodeBonus({...file,description:line},next),false,line);
  }
});
for (const separator of ["\n","\r\n"]) {
  test("a split bonus heading applies only to the adjacent chapter (" + (separator === "\n" ? "LF" : "CRLF") + ")", () => {
    const row = description => ({...chapterFile(2),description});
    const file = row("Harbour S01E02" + separator + "Behind the Scenes");
    assert.deepEqual(recheck(chapterFile(1),[file]),[]);
    assert.deepEqual(recheck(chapterFile(1),[file],{next:{...chapter(2),title:"Behind the Scenes"}}),[file]);
    for (const note of ["Subtitles: Behind the Scenes","Includes Behind the Scenes","Behind the Scenes available",
      separator + "Behind the Scenes","Audio: English" + separator + "Behind the Scenes"]) {
      const full = row("Harbour S01E02" + separator + note);
      assert.deepEqual(recheck(chapterFile(1),[full]),[full],note);
    }
    assert.equal(episodeBonus(row("Harbour S01E03" + separator + "Behind the Scenes"),chapter(2)),false);
  });
}
test("a series or episode called Behind the Scenes stays a full-length option", () => {
  const episode = releaseFile("Harbour","S01E02","Behind.the.Scenes.");
  const ordinary = chapterFile(2);
  for (const key of ["title","name"]) {
    const next = { ...chapter(2), [key]:"Behind the Scenes" };
    assert.deepEqual(recheck(chapterFile(1),[episode,ordinary],{next}),[episode,ordinary]);
  }
  const first = releaseFile("Behind.the.Scenes","S01E01"), right = releaseFile("Behind.the.Scenes","S01E02");
  const clip = releaseFile("Behind.the.Scenes","S01E02","Behind.the.Scenes.");
  assert.deepEqual(recheck(first,[clip,right]),[right]);
});
for (const kind of ["featurette","small file","size text","behind the scenes","deleted scenes"]) {
  test("selection parity keeps the normal episode before likely extras (" + kind + ")", () => {
    const first = chapterFile(1), right = chapterFile(2);
    const bonus = ["behind the scenes","deleted scenes","featurette"].includes(kind);
    const extra = releaseFile("Harbour","S01E02",bonus ? kind.replaceAll(" ",".") + "." : "Extra.Material.");
    extra.description = "English";
    if (kind === "small file") extra.behaviorHints.videoSize = 90_000_000;
    if (kind === "size text") extra.description += "\n90 MB";
    assert.deepEqual(recheck(first,[extra,right]),bonus ? [right] : [right,extra]);
    assert.deepEqual(recheck(first,[extra]),bonus ? [] : [extra]);
    if (bonus) assert.deepEqual(recheck(first,[extra],{next:{...chapter(2),title:kind}}),[extra]);
  });
}
for (const path of ["dl?id=k#", "v/abc#?id=k#", "v/abc#?id=tt7:1:#", "v/120#", "p/" + packHash + "/#",
  "stream?file_index=1#", "stream?id=k#&sig=s#", "stream?id=k#&uuid=abc#", "stream?hash=" + packHash + "&idx=#",
  "play?token=t#", "play?key=k#", "play?v=v#", "play?hash=a#", "play?id=k#"]) {
  test("episode recheck separates corroborated file identities from signed variants (" + path + ")", () => {
    const link = (n, id = n) => chapterFile(n, chapterName(n), path.replace("tt7:1:#","tt7:1:" + n).replaceAll("#", id));
    const first = link(1, 0), next = link(2, 1);
    assert.deepEqual(recheck(first, [link(3, 3), next]), [next]);
    assert.deepEqual(recheck(first, [{ ...next, url:first.url }]), []);
    assert.equal(preloadEpisodeFile(next, []), false);
  });
}
test("episode recheck allows an episode id beside the right hint only", () => {
  const first = chapterFile(1), next = chapterFile(2, chapterName(2), "dl?id=file2");
  const changed = { ...next, url:next.url.replace("media.invalid","other.invalid") };
  assert.deepEqual(recheck(first, [next,changed]), [next,changed]);
  assert.deepEqual(recheck({ ...first, url:next.url.replace("2","1") }, [chapterFile(2)]), [chapterFile(2)]);
  for (const selector of ["id=tt7:1:3", "id=tt8:1:2", "id=k2&id=k3","id=k2&file_id=3","id=k2&url=https://other.invalid",
    "id=tt7:1:2&proxy_headers=X", "id=tt7:1:2&headers=referer", "file_index=8"]) {
    const bad = chapterFile(2, chapterName(2), "dl?" + selector);
    bad.fileIdx = 7;
    assert.deepEqual(recheck(first, [bad]), [], selector);
  }
});
for (const bad of ["stream?link=" + packHash, "stream?link=magnet%3A%3Fxt%3Durn%3Abtih%3A" + packHash,
  "stream?magnet=" + packHash, "play/" + packHash + "/2", "p/" + packHash + "/2",
  "v/k?magnet=1", "s/tt7:1:3/c", "s/tt7:1:3.mkv", "s/tt8:1:2/2", "S02/1080p/02.mkv",
  "Season%202/1080p/02.mkv", "Season.2.1080p/1080p/02.mkv"]) {
  test("episode recheck rejects another transport or conflicting folder (" + bad + ")", () => {
    const first = chapterFile(1), other = chapterFile(2, chapterName(2), bad);
    assert.deepEqual(recheck(first, [other]), []);
  });
}
test("episode recheck recognises opaque season and episode addresses", () => {
  const link = path => ({ name:"1080p", url:"https://media.invalid/" + path, behaviorHints:{ bingeGroup:"edition" } });
  const first = link("k/1/1"), next = link("k/1/2");
  assert.deepEqual(recheck(first, [link("k/2/2"), link("k/1/3"), next]), [next]);
  const a = link("stream/a?token=first"), b = link("stream/b?token=old");
  assert.deepEqual(recheck(a, [link("stream/b?token=second")], { previous:[a,b] }), []);
  assert.deepEqual(recheck(a, [link("stream/b?expires=2100000000"), link("stream/c")], { previous:[a,b] }), []);
});
for (const provider of ["Amz","Goog"]) {
  test("episode recheck recognises standard signed file metadata (" + provider + ")", () => {
    const signed = (n, header, expires = "86400") => {
      const item = chapterFile(n);
      const now = new Date().toISOString().replace(/[-:]/g,"").replace(/\.\d+Z/,"Z");
      const fields = new URLSearchParams({ "response-content-disposition":header });
      for (const [key,value] of Object.entries({ Date:now, Expires:expires, Credential:"key/date/region/service",
        Algorithm:"TEST", SignedHeaders:"host", Signature:"sig" })) fields.set("X-" + provider + "-" + key,value);
      item.url += "?" + fields;
      return item;
    };
    const file = chapterName(2);
    for (const meta of ['attachment; filename="' + file + '"', "inline; filename=" + file, "attachment; filename*=UTF-8''" + file]) {
      const good = signed(2,meta);
      assert.deepEqual(recheck(chapterFile(1), [signed(2,meta.replace("S01E02","S01E03")),signed(2,meta,"0"),good]), [good]);
    }
  });
}
for (const shape of ["short name","short generic","video_1080","empty request","folder hint","language folder",
  "store","config slash","Provider HD","notWebReady","HLS","HLS no hint","64 hex","hash inside","index",
  "no group through episode 1","no group on episode 2","no team","no group or team"]) {
  test("episode recheck accepts a corroborated same-installation release (" + shape + ")", () => {
    const release = n => {
      let file = chapterName(n);
      if (shape.includes("team")) file = file.replace("-Crew","");
      if (shape === "store") file = file.replace("WEB-DL","iT.WEB");
      if (shape === "Provider HD") file = file.replace("1080p.","");
      const item = chapterFile(n, file), hints = item.behaviorHints;
      const hash = String(n).repeat(40);
      if (shape === "short name") item.url = item.url.replace(file,"Harbour.S01E0" + n + ".mkv");
      if (shape === "short generic") item.url = item.url.replace(file,n + "/stream.v2.mkv");
      if (shape === "video_1080") item.url = item.url.replace(file,n + "/video_1080.mp4");
      if (shape === "empty request") hints.proxyHeaders = { request:{} };
      if (shape === "folder hint") hints.filename = "Harbour/Season 1/" + file;
      if (shape === "language folder") item.url = item.url.replace(file,"fr/" + file);
      if (shape === "config slash") item.url = item.url.replace(file,"a%2Fb/" + file);
      if (shape === "Provider HD") item.name = "Provider HD";
      if (shape === "notWebReady") hints.notWebReady = true;
      if (shape.startsWith("HLS")) item.url = item.url.replace(file,n + "/master.m3u8");
      if (shape === "HLS no hint") delete hints.filename;
      if (shape === "64 hex") hints.bingeGroup = "service|rd|" + String(n).repeat(64);
      if (shape === "hash inside") hints.bingeGroup = "service|" + hash + "|rd";
      if (shape === "index") hints.bingeGroup = "service|" + packHash + "|" + n;
      if (shape === "no team") hints.bingeGroup = "service|" + hash;
      if (shape === "no group or team" || (shape === "no group through episode 1" && n === 1) ||
          (shape === "no group on episode 2" && n === 2)) delete hints.bingeGroup;
      return item;
    };
    const first = release(1), next = release(2);
    assert.deepEqual(recheck(first, [next]), [next]);
    if (shape.startsWith("HLS") || ["config slash","notWebReady"].includes(shape)) assert.equal(preloadEpisodeFile(next, []), false);
  });
}
for (const [host,path] of [["media.addon.invalid","media"],["cdn.invalid","strem"],["cdn.invalid","api/link"],
  ["cdn.invalid","encoded"],["cdn.invalid","KEY"],["cdn.invalid","kEY_More"]]) {
  test("episode recheck keeps installed destinations out of media reads (" + host + "/" + path + ")", () => {
    const address = { url:"https://" + host + "/" + path + "/" + chapterName(2) };
    assert.equal(preloadEpisodeFile(address, ["https://addon.invalid/realdebrid=KEY%7Csort=size/encoded==/manifest.json",
      "https://another.invalid/manifest.json?cfg=rd%3DkEY_More"]), false);
  });
}

for (const shape of ["[SubsPlease] Harbour - 0# (1080p) [ABCD1234]", "Harbour - 0# (1080p HEVC)",
  "Harbour - 0# [BD 1080p]", "Harbour - 0# [x265][1080p]", "Harbour - 0# WEB 1080p",
  "Harbour - 0# BluRay 1080p", "Harbour - 0# - Title [1080p]", "Harbour 0# (1080p x264)",
  "[Crew]_Harbour_-_0#_(1080p_x264)", "Harbour.10#.BluRay.1080p", "Harbour.0#of06.BluRay.1080p",
  "Harbour.Folge.#.German.BluRay", "Harbour.Part.#.BluRay", "0#", "0# - Night Train 1080p"]) {
  test("episode recheck reads chapter before release tags (" + shape + ")", () => {
    const release = n => chapterFile(n, shape.replace("#", n) + ".mkv");
    const right = release(2), wrong = release(3);
    const audio = shape.includes("German") ? { language:"de" } : {};
    assert.deepEqual(recheck(release(1), [wrong, right], audio), [right]);
    assert.deepEqual(recheck(release(1), [wrong], audio), []);
  });
}
for (const suffix of [" (1080p)", " [1080p]", " 1080p WEB-DL"]) {
  test("episode recheck correlates absolute numbers only with the watched chapter (" + suffix + ")", () => {
    const release = n => chapterFile(n, "[Crew] Harbour - " + n + suffix + ".mkv");
    const first = release(13), right = release(14), target = numberedChapters(13,14);
    assert.deepEqual(recheck(first, [release(15), release(13), right], target), [right]);
    assert.deepEqual(recheck(first, [release(15)], target), []);
  });
}
test("episode recheck recognises the ordinal season before a dash", () => {
  const release = n => chapterFile(n, "[Crew] Harbour 2nd Season - 0" + n + " (1080p).mkv");
  const right = release(2);
  assert.deepEqual(recheck(release(1), [release(3),right], { from:chapter(1,2), next:chapter(2,2) }), [right]);
});
test("episode recheck keeps the watched absolute sequence distinct from season-local titles", () => {
  const release = n => chapterFile(n,"[Crew] Harbour - " + n + " (1080p).mkv");
  const first = release(13), right = release(14);
  assert.deepEqual(recheck(first, [release("02"),right], numberedChapters(13,14)), [right]);
});
test("episode recheck keeps the installation, grade and cut when groups vary", () => {
  for (const missing of [true,false]) for (const change of ["other title", "different service", "lower", "remux", "different team",
    "missing team", "different folder", "only height", "missing quality", "unknown link", "unrelated server"]) {
    const first = chapterFile(1), next = chapterFile(2);
    if (missing) delete next.behaviorHints.bingeGroup;
    else {
      first.behaviorHints.bingeGroup = "service|" + "a".repeat(64) + "|rd";
      next.behaviorHints.bingeGroup = "service|" + "b".repeat(64) + "|rd";
    }
    if (change === "different service") next.name = "[AD+] 1080p";
    if (change === "unrelated server") next.url = next.url.replace("media.invalid","unrelated.invalid");
    if (change === "unknown link") { delete next.behaviorHints.filename; next.url = "https://media.invalid/opaque"; }
    if (change === "different folder") next.behaviorHints.filename = "Season 2/" + chapterName(2);
    const variation = {
      "other title":["Harbour","Elsewhere"], "lower":["1080p","720p"], "remux":["WEB-DL","BluRay.REMUX"],
      "different team":["Crew","Others"], "missing team":["-Crew",""], "missing quality":["1080p.",""],
      "only height":["WEB-DL.HEVC-Crew",""],
    }[change];
    if (variation) {
      next.url = next.url.replace(...variation);
      next.behaviorHints.filename = next.behaviorHints.filename.replace(...variation);
    }
    if (!missing && change === "unrelated server") continue;
    assert.deepEqual(recheck(first,[next]),[],String(missing) + " " + change);
  }
});
test("episode recheck rejects explicit lies even on short addresses and signed aliases", () => {
  for (const path of ["stream?id=S01E03", "stream?id=2x02", "movie/Another.Title.2023.1080p.WEB-DL.mkv",
    "v/Harbour.S01E03.mkv", "video_720.mp4", "config/..%2Fsecret/" + chapterName(2),
    "Season%202/1080p/" + chapterName(2), "media/other.S01E02.mkv", "show/tt7:1:3/02",
    "stream?file_idx=02&fileIndex=3", chapterName(2) + "?X-Amz-SignedHeaders=x-secret",
    chapterName(2) + "?X-Goog-SignedHeaders=host&headers=X"]) {
    assert.deepEqual(recheck(chapterFile(1), [chapterFile(2,chapterName(2),path)]), [],path);
  }
  for (const file of ["Another.Title.2023.1080p.WEB-DL.mkv", "Another.Title.1080p.WEB-DL.mkv"]) {
    assert.deepEqual(recheck(chapterFile(1), [chapterFile(2,file)]), [],file);
  }
});
for (const label of ["WEB-DL DDP5.1 1080p", "H.265 1080p", "Atmos 7.1 1080p", "Harbour Season 1 1080p",
  "Harbour.2019.1080p.WEB-DL", "Seeders 120 1080p", "Server 1 1080p", "Mirror 1 1080p", "Provider 5.1 1080p",
  "Harbour Seasons 1-5 1080p", "Harbour Season 1-5 1080p", "HDR 10 1080p", "Vid Server 3 1080p", "The 4400 1080p"]) {
  test("episode recheck ignores measurements and catalogue labels (" + label + ")", () => {
    const first = chapterFile(1), next = chapterFile(2);
    next.description = label;
    assert.deepEqual(recheck(first, [next]), [next]);
    first.name = "[RD+] " + label;
    assert.deepEqual(recheck(first, [next]), [next]);
  });
}
for (const title of ["Extra.Time", "Bonus.Round", "Trailer.Park", "Sample.Day", "Preview.Night", "Extras"]) {
  test("episode recheck distinguishes a chapter title from a bonus file (" + title + ")", () => {
    const release = word => chapterFile(2, chapterName(2).replace("1080p", word + ".1080p"));
    const next = release(title);
    assert.deepEqual(recheck(chapterFile(1), [release("SAMPLE"), release("Trailer"), next],
      { next:{...chapter(2), title:title === "Extras" ? title : "Episode 2"} }), [next]);
  });
}
for (const shape of ["Other.Movie", "Harbour.The.Movie", "Harbour.Behind.the.Scenes", "Harbour.S01.Featurettes",
  "Harbour.S01.Extras", "Harbour.S01E02.SAMPLE", "Harbour.S01E02.Trailer", "Harbour.S01E02-E03"]) {
  test("episode recheck refuses another video on a scoped listing (" + shape + ")", () => {
    const wrong = chapterFile(2, shape + ".1080p.WEB-DL.English.HEVC-Crew.mkv");
    const right = chapterFile(2);
    assert.deepEqual(recheck(chapterFile(1), [wrong,right]), [right]);
  });
}
for (const pack of ["S01-S05", "S01 - S05", "S01 S02 S03", "S01.to.S05", "Season 1 S01 (1080p) + Extras",
  "Season 1 Complete Pack", "S01E01-E10", "S01E01-10"]) {
  test("episode recheck strips a pack heading only above the exact file (" + pack + ")", () => {
    const next = chapterFile(2);
    for (const field of ["description","title"]) {
      next[field] = "Harbour " + pack + "\n📄 " + chapterName(2) + "\n👤 8 💾 1.5 GB";
      assert.deepEqual(recheck(chapterFile(1), [next]), [next]);
      next[field] = "Harbour " + pack + "\n📄 " + chapterName(3);
      assert.deepEqual(recheck(chapterFile(1), [next]), []);
      delete next[field];
    }
  });
}
for (const [without, withAudio] of [["ITA.FRE","ENG.ITA"], ["MULTi.FRENCH","MULTi.English"],
  ["Audio: Italian, French","Audio: English, Italian"], ["🇮🇹 🇫🇷","🇬🇧 🇮🇹"]]) {
  test("episode recheck gives mixed audio with the heard language priority (" + withAudio + ")", () => {
    const sound = (tag, route) => ({ ...chapterFile(2, chapterName(2), route), description:tag });
    const a = sound(without,"a"), b = sound(withAudio,"b"), c = sound("English","c"), d = sound("","d");
    assert.deepEqual(recheck(chapterFile(1), [a,b]), [b,a]);
    assert.deepEqual(recheck(chapterFile(1), [a,d,b,c]), [c,b,d,a]);
  });
}
for (const path of ["/api/v1/proxy/e.auth.$code/", "/api/v1/proxy/u.$code.key/",
  "/api/v1/debrid/playback/key/-/$code/", "/api/v1/debrid/playback/$code/-/data/key/",
  "/api/v1/debrid/playback/key/-/$code/data/", "/api/v1/debrid/playback/key/-/data/$code/"]) {
  const item = (n, code) => {
    const member = serviceFile(n,path.replace("$code",code) + "$file");
    member.behaviorHints.videoSize = 3_000_000_000;
    return member;
  };
  test("verified provider slots keep the exact public episode member (" + path + ")", () => {
    const control = item(2,"FHBlQSm");
    const accepts = serviceSelector(control);
    for (const token of ["aA-S2-pZ","yH_s3_Njs","vT9wY5TqB1N-S03-a3sKf2YmL92","agg_sample_bCD"]) {
      const incoming = item(3,token);
      assert.ok(accepts(incoming),token);
      assert.ok(serviceSelector(item(2,token))(item(3,"FHBlQSm")),token);
      assert.equal(preloadEpisodeFile(incoming,[]),false);
      assert.equal(accepts(item(4,token)),undefined);
      assert.equal(accepts({...incoming,description:"Harbour S02E04"}),undefined);
      assert.equal(accepts({...incoming,title:"Sample"}),undefined);
    }
  });
  test("verified provider slots preserve standalone audio and installation checks (" + path + ")", () => {
    const current = {...item(2,"yH_s3_Njs"),description:"Audio: English"};
    const next = {...item(3,"yH_s3_Njs"),description:"Audio: English"};
    const from = {season:2,episode:2,id:"tt7:2:2"};
    const anchor = reanchor(sourceAnchor([{transportUrl:"a",streams:[current]}],current,"en",from),1920,1080);
    assert.ok(anchor);
    const listed = base => admittedGroups([group(base,next)],anchor,EMPTY_RELEASES,undefined,nextServiceEpisode);
    assert.deepEqual(listed("a"),[group("a",next)]);
    assert.deepEqual(listed("b"),[]);
    next.description = "Audio: French";
    assert.deepEqual(listed("a"),[]);
  });
  test("verified provider slots keep real path and file contradictions (" + path + ")", () => {
    const accepts = serviceSelector(item(2,"FHBlQSm"));
    const next = item(3,"wc_S09_rKf");
    const url = next.url;
    for (const changed of [url.replace("media.invalid","another.invalid"),url.replace("https:","http:"),
      url.replace(codeFile(3),codeFile(4)),url.replace("Harbour.","Another.Show."),url + "?season=2&episode=4",
      url + "?redirect=https%3A%2F%2Fother.invalid",url.replace("wc_","wc%2F"),url.replace("wc_","wc%252F"),
      url.replace("wc_","wc%5C"),url.replace("/api/","/custom/"),url.replace("/api/","/S02E04/api/"),
      url.replace("/Harbour","/secret/../Harbour"),url.replace("/Harbour","/secret/%2e%2e/Harbour")]) {
      assert.equal(accepts({...next,url:changed}),undefined,changed);
    }
    for (const field of ["name","title","description"]) {
      assert.equal(accepts({...next,[field]:"Harbour S02E04 1080p"}),undefined);
    }
    for (const code of ["S02E04","Episode-4","Season-4","2x04","S03","wc_S09E07_rKf","nJ-Ep4-kU","kK-5x1-Mf",
      "aB_S07dZ_random-3x4-4rE","2mQ_S2E3-vY_S2E04_3K","yH_s3_Njs_E7_rKf","Harbour-S03-Complete"]) {
      assert.equal(accepts(item(3,code)),undefined,code);
    }
    for (const missing of ["filename","videoSize","bingeGroup"]) {
      const unproven = item(3,"yH_s3_Njs");
      delete unproven.behaviorHints[missing];
      assert.equal(accepts(unproven),undefined,missing);
    }
  });
}
for (const address of ["/api/v1/engine/stream/$code", "/api/v1/proxy/e.z0Ww4kQj17D.$code/$file",
  "/api/v1/debrid/playback/key/-/data/$code/$file", "/dl/$code/$file", "/dl/$code.mkv"]) {
  test("compressed route data is neither a chapter nor permission for another file (" + address + ")", () => {
    const link = (n, code) => serviceFile(n, address.replace("$code", code));
    const accepts = serviceSelector(link(2, opaqueCode + "2"));
    for (const code of [opaqueCode + "3", opaqueCode.replace("E7", "2x"), opaqueCode.replace("E7", "04"), opaqueCode.replace("E7", "-576"),
      "ABcdEaNNdPQrTCXvXTnTRy", "e5b2c3d4e5f60718293a4b5c6d7e8f9012345678", opaqueCode.repeat(38)]) {
      const next = link(3, code);
      assert.ok(accepts(next), code.length + " characters");
      assert.equal(preloadEpisodeFile(next, []), false);
      assert.equal(accepts(link(4, code)), undefined);
    }
    for (const code of ["E04", "Season-4", "Episode-4", "2x04", "Harbour.E04.A.Story.About.A.New.Friend",
      opaqueCode.replace("E7", "S02E04"), opaqueCode.replace("E7", "-S02.EP04"), opaqueCode.replace("E7", "-2x04")]) {
      assert.equal(accepts(link(3, code)), undefined, code);
    }
    const next = link(3, opaqueCode + "3");
    for (const url of [next.url.replace("media.invalid", "another.invalid"), next.url.replace("https:", "http:"),
      next.url.replace("media.invalid", "media.invalid:9443"), next.url + "?url=https%3A%2F%2Fother.invalid",
      next.url + "?season=2&episode=4", next.url.replace("/api/", "/unrelated/").replace("/dl/", "/unrelated/")]) {
      assert.equal(accepts({ ...next, url }), undefined);
    }
    assert.equal(accepts({ ...next, description: codeFile(4) }), undefined);
  });
}
test("compressed route keeps all episode labels and separators, including ranges and a conflicting second label", () => {
  const link = (n, code) => serviceFile(n, "/dl/" + code + ".mkv");
  const accepts = serviceSelector(link(2, opaqueCode));
  const k = "pZ2GhY6Nca4P82UvX2elUR1YQn";
  for (const middle of ["S02E03-" + k + "-S02E04", "S02E04-" + k + "-S02E03", "S2E4", "Episode-04", "ep4", "2x4",
    "E04", "S02E03-E04", "S02E03-04", "S02E03E04"]) {
    assert.equal(accepts(link(3, k + "-" + middle + "-" + k)), undefined, middle);
  }
  assert.equal(accepts(link(3, k + "S02E04")), undefined);
  for (const middle of ["S02E03", "S2E3", "Episode-03", "2x03", "S02E03-" + k + "_04"]) {
    assert.ok(accepts(link(3, k + "-" + middle + "-" + k)), middle);
  }
});
for (const kind of ["e.", "u.", "", "single"]) {
  test("compressed route only recognizes complete proxy keys (" + kind + ")", () => {
    const path = key => "/api/v1/proxy/" + key + "/$file";
    const key = n => (kind === "single" ? "" : kind + opaqueCode + ".") + opaqueCode.repeat(16) + n;
    const accepts = serviceSelector(serviceFile(2, path(key(2))));
    assert.ok(accepts(serviceFile(3, path(key(3)))));
    for (const invalid of ["e..data", ".xx", "e.abc.def.ghi", "too.long." + "k".repeat(5000), "abc+def", "e.example."]) {
      assert.equal(accepts(serviceFile(3, path(invalid))), undefined, invalid.slice(0, 16));
    }
  });
}
test("compressed route never reads the proxy format marker as a chapter label", () => {
  const path = auth => "/api/v1/proxy/e." + auth + "." + opaqueCode + "/$file";
  const accepts = serviceSelector(serviceFile(2, path(opaqueCode + "2")));
  assert.ok(accepts(serviceFile(3, path("07_" + opaqueCode))));
  assert.equal(accepts(serviceFile(3, path("E07_" + opaqueCode))), undefined);
});
for (const route of ["/dl/" + opaqueCode, "/api/v1/engine/stream/" + opaqueCode,
  "/api/v1/debrid/playback/key/-/data/" + opaqueCode]) {
  test("compressed route with a hidden file requires the filename itself to confirm the edition (" + route.slice(0, route.lastIndexOf("/")) + ")", () => {
    const link = n => serviceFile(n, route + n + (route.includes("/playback/") ? "/unknown" : ""));
    const accepts = serviceSelector(link(2));
    assert.ok(accepts(link(3)));
    for (const omitted of ["1080p.", "BluRay.REMUX.", "-Group"]) {
      const next = link(3);
      next.name += " BluRay REMUX";
      next.behaviorHints.filename = next.behaviorHints.filename.replace(omitted, "");
      assert.equal(accepts(next), undefined, omitted);
    }
  });
}
test("delivery protections pair redirect flags with the same route before a named file can open", () => {
  const file = n => serviceFile(n, "/d/A" + n + "/$file");
  const signed = n => serviceFile(n, "/d/A" + n + "/$file?redirect=true");
  const accepts = serviceSelector(signed(2));
  const next = signed(3);
  assert.ok(accepts(next));
  assert.equal(preloadEpisodeFile(next, []), false);
  assert.equal(serviceSelector(file(2))(next), undefined);
  for (const url of [next.url + "&redirect=true", next.url.replace("media.invalid", "other.invalid"),
    next.url.replace("/d/", "/other/"), next.url.replace("=true", "=false")]) {
    assert.equal(accepts({ ...next, url }), undefined);
  }
});
for (const slot of [0, 1, 2, 3]) {
  test("compressed route preserves readable playback folder " + slot, () => {
    const path = (n, value) => {
      const parts = ["key", "-", "data", opaqueCode + n];
      parts[slot] = value;
      return serviceFile(n, "/api/v1/debrid/playback/" + parts.join("/") + "/$file");
    };
    const accepts = serviceSelector(path(2, opaqueCode + "a"));
    assert.ok(accepts(path(3, opaqueCode + "b")));
    for (const value of ["Episode-4", "E04", "2x04", "S02E04", "Season-4", "S02.EP04"]) {
      assert.equal(accepts(path(3, value)), undefined, value);
    }
  });
}

test("an expired signed link cannot outrank an available matching episode", () => {
  const fresh = row("A 1080p WEB-DL");
  for (const suffix of ["?e=1", "?expires=1&exp=2160000000", "?X-Amz-Date=20190524T000000Z&X-Amz-Expires=30"]) {
    const expired = row("A 2160p WEB-DL", { url: "https://media.invalid/second.mp4" + suffix });
    assert.equal(pick([group("a", expired)]), undefined);
    assert.equal(pick([group("a", expired, fresh)]), fresh.name);
  }
});

test("the watched installation and release are checked before the highest score", () => {
  const groups = [
    group("b", row("B 2160p REMUX")),
    group("a", row("A 2160p BluRay", { behaviorHints: { bingeGroup: "another" } }), row("A 1080p WEB-DL")),
  ];
  assert.equal(pick(groups), "A 1080p WEB-DL");
});

test("the Instant filter retains a title word and explicit provider evidence for the next episode", () => {
  for (const prefix of ["", "⚡ ", "(Instant RD) "]) {
    const extra = prefix ? { infoHash: "a".repeat(40), fileIdx: 0 } : {};
    const anchor = reanchor(proof(row(prefix + "Pilot 1080p", extra)), 1920, 1080);
    const next = row(prefix + "The Waiting Game 1080p", prefix ? { ...extra, fileIdx: 1 } : extra);
    const [allowed] = applyStreamFilters([{ transportUrl: "a", addonName: "Same name", streams: [next] }],
      { hideWords: "", requireWords: "", safetyFilter: "off", instantOnly: true });
    assert.equal(pick([group("a", ...(allowed?.streams ?? []))], anchor), next.name);
  }
});

for (const mode of ["title","link","clip","dead","year","unknown","opaque","language","mixed","torrent","smaller",
  "team abroad","foreign host","missing cache","expired","ambiguous","no listing","retry","missing proof","refused title","bonus"]) {
  test("other release follows only a verified advance (" + mode + ")", () => {
    const file = (n, team, suffix = "") => {
      const filename = "Harbour.S01E0" + n + suffix + ".1080p.WEB-DL.AV1-" + team + ".mp4";
      return { name:"[RD+] 1080p", url:"https://media.invalid/" + filename,
        behaviorHints:{ filename, bingeGroup:team, videoSize:1_500_000_000 } };
    };
    const from = chapter(1), next = mode === "retry" ? from : chapter(2);
    const prior = file(1,"Crew"), refused = file(mode === "dead" ? 2 : 3,"Crew");
    const row = file(next.episode,"Other",".High.Tide");
    const alter = (item, a, b) => {
      item.behaviorHints.filename = item.behaviorHints.filename.replace(a,b);
      item.url = item.url.replace(a,b);
    };
    if (mode === "title") alter(refused,"Harbour.S01E03","Rivals.S01E02");
    if (mode === "link") { alter(refused,"E03","E02"); refused.url += "?e=1"; }
    if (mode === "clip") alter(refused,"E03","E02.Behind.The.Scenes");
    if (mode === "year") alter(row,"Harbour","Harbour.2021");
    if (mode === "opaque") {
      prior.url = "https://media.invalid/api/v1/debrid/playback/config/-/FHBlQSmfirst/unknown";
      row.url = prior.url.replace("first","next");
    }
    if (mode === "language") row.description = "Audio: French";
    if (mode === "mixed") row.description = "Audio: English, French, German";
    if (mode === "team abroad") row.description = "Audio: French, German";
    if (mode === "torrent") { delete row.url; row.infoHash = "b".repeat(40); row.fileIdx = 1; }
    if (mode === "smaller") { row.name = "[RD+] 720p"; alter(row,"1080p","720p"); }
    if (mode === "foreign host") row.url = row.url.replace("media.invalid","other.invalid");
    if (mode === "missing cache") row.name = "1080p";
    if (mode === "expired") row.url += "?e=1";
    if (mode === "refused title") alter(row,"Harbour","Rivals");
    if (mode === "bonus") alter(row,"High.Tide","Extras");
    const reply = streams => [{ transportUrl:"a", addonName:"A", streams }];
    const audio = mode === "unknown" ? "" : "en";
    const watched = episodeSource(reply([prior]),prior,audio,from,next,
      { width:1920,height:1080,language:audio },null,mode === "retry" ? "retry" : "next",mode === "missing proof" ? undefined : "Harbour");
    const rows = [refused,row], raw = reply(rows);
    if (mode === "ambiguous") raw[0].incompleteIdentity = true;
    const releases = { verdict:item => mode === "dead" && item === refused ? "dead" : undefined };
    const actual = bingePick([group("a", ...rows)],watched,0,[],releases,"",next,mode === "no listing" ? undefined : raw);
    assert.equal(actual,["title","link","clip","dead","year","unknown","opaque","mixed"].includes(mode) ? row : undefined);
  });
}

test("a different release without a measured named episode is manual only", () => {
  assert.equal(pick([group("a", row("A 2160p", { behaviorHints: { bingeGroup: "another" } }))]), undefined);
});

test("same name and same release on another installation cannot take over", () => {
  assert.equal(pick([group("a", row("A 720p")), group("b", row("B 2160p REMUX"))]), undefined);
});

test("below-floor alternatives do not enter an automatic chain", () => {
  const rows = [group("a", row("A 720p WEB-DL")), group("b", row("B 480p WEB-DL"))];
  assert.equal(pick(rows), undefined);
  assert.deepEqual(admittedGroups(rows, watched(), EMPTY_RELEASES), []);
});

test("an unlabelled source from the watched release still needs a choice", () => {
  assert.equal(pick([group("a", row("A WEB-DL"))]), undefined);
});

test("raw torrents cannot follow an instant source even when the desktop server is available", async t => {
  const location = globalThis.location;
  globalThis.location = { origin: "https://web.vortx.tv" };
  t.after(() => { delete globalThis.__TAURI__; globalThis.location = location; });
  globalThis.__TAURI__ = { core: { invoke: async () => "http://127.0.0.1:11470" } };
  const desktop = await import("./desktop.ts");
  assert.equal(await desktop.primeTorrentServer(), true);
  const raw = row("A 2160p WEB-DL", { url: undefined, infoHash: "a".repeat(40), fileIdx: 0 });
  const groups = [group("a", raw)];
  assert.equal(pickPreferred(groups, 0, undefined, EMPTY_RELEASES, ""), raw, "still available to the viewer");
  assert.equal(pick(groups), undefined);
  assert.equal(proof(raw), null);
});

test("a label is not a measurement and an absent anchor never auto-plays", () => {
  const groups = [group("a", row("A 2160p REMUX"))];
  assert.equal(pick(groups, null), undefined);
  assert.equal(pick(groups, proof(groups[0].streams[0])), undefined);
});

test("the quality cap can be lifted to the measured floor", () => {
  const groups = [group("a", row("A 720p WEB-DL"), row("A 1080p WEB-DL"), row("A 2160p WEB-DL"))];
  assert.equal(pick(groups, watched(), 720), "A 1080p WEB-DL");
  assert.equal(pick(groups, watched(1280, 720), 720), "A 720p WEB-DL");
  assert.equal(pick(groups, watched(3840, 2160), 1080), "A 2160p WEB-DL");
});

test("a dead link never grants permission for a different installation", () => {
  const dead = { isEmpty: false, verdict: s => s.name.includes("dead") ? "dead" : null };
  const groups = [group("a", row("A 1080p WEB-DL dead")), group("b", row("B 1080p WEB-DL"))];
  assert.equal(pick(groups, watched(), 0, dead), undefined);
  assert.equal(pick([groups[0]], watched(), 0, dead), undefined);
});

test("retain the exact cropped height as well as its quality class", () => {
  const seen = watched(1920, 800);
  assert.equal(seen.floor, 1080);
  assert.equal(seen.height, 800);
  assert.equal(watched(1280, 720).height, 720, "a manual pick starts its own floor");
  assert.equal(watched(3840, 2160).height, 2160);
});

test("invalid decoded dimensions never become proof", () => {
  for (const bad of [0, -1, null, NaN, Infinity, 1.5]) {
    assert.equal(watched(bad, 1080), null);
    assert.equal(watched(1920, bad), null);
  }
});

test("missing, malformed and conflicting audio proof requires a manual choice", () => {
  for (const description of ["", "Hindi", "Hindi English", "English subtitles", "English dual audio"]) {
    assert.equal(proof(row("A 1080p", { description })), null);
  }
  assert.equal(proof(row("A 1080p"), "en-GB").language, "en");
  assert.equal(proof(row("A 1080p"), "hi"), null);
});

test("an observed English track can admit a stable direct Usenet member without trusting its missing audio label", () => {
  const from = { id: "from", season: 1, episode: 1 };
  const next = { id: "next", season: 1, episode: 2 };
  const file = (episode, english) => {
    const filename = `Harbour.S01E0${episode}.2160p.WEB-DL.x264-Crew.mp4`;
    return row(`Easynews 2160p${english ? " English" : ""}`, {
      description: "",
      url: `https://easy.invalid/opaque-${episode}?token=${episode}`,
      behaviorHints: {
        filename, bingeGroup: "edition", videoHash: `abcdef012345678${episode}`, videoSize: 4_000_000_000,
      },
    });
  };
  const current = file(1, true), candidate = file(2, false);
  const groups = [group("a", current)];
  const watched = reanchor(sourceAnchor([{ transportUrl: "a", addonName: "Easynews", streams: [current] }], current, "en", from), 3840, 2160);
  const cold = coldSource(groups, current, "en", from, next, watched,
    { width: 3840, height: 2160, current: () => true }, true, "Harbour");
  assert.ok(cold, "stable direct Usenet playback should create a cold handoff");
  assert.equal(cold.accepts(candidate), true, "runtime English proof, not the missing label, admits the exact member");
  for (const change of [{ videoSize: undefined }, { videoSize: "123" }, { videoSize: 0 },
    { videoHash: "0000000000000000" }, { bingeGroup: "another-edition" },
    { filename: "Harbour.S01E03.2160p.WEB-DL.x264-Crew.mp4" }]) {
    assert.equal(cold.accepts({ ...candidate, behaviorHints: { ...candidate.behaviorHints, ...change } }), false);
  }
});

const directNews = (episode, ext) => {
  const filename = `Harbour.S01E0${episode}.2160p.WEB-DL.x264-Crew.${ext}`;
  return row("Easynews 2160p", {
    description: "",
    url: `https://media.invalid/files/${filename}`,
    behaviorHints: { filename, bingeGroup: "edition", videoSize: 4_000_000_000 },
  });
};

test("a unique HTTPS Usenet file can use its exact episode filename without a video hash", () => {
  const from = { id: "from", season: 1, episode: 1 }, next = { id: "next", season: 1, episode: 2 };
  for (const ext of ["mp4", "webm"]) {
    const current = directNews(1, ext), candidate = directNews(2, ext);
    const publication = (...streams) => [{ transportUrl: "a", addonName: "Easynews", streams }];
    const cold = (observed, ...extra) => coldSource(publication(current, ...extra), current, "en", from, next, null,
      observed && { width: 3840, height: 2160 }, true, "Harbour");
    const proof = cold(true);
    assert.ok(proof?.accepts(candidate), ext);
    for (const offer of [{ title:"P2P" },{ description:"P2P" },{ name:"Easynews 2160p (P2P)" },
      { sources:["dht:" + packHash] }]) {
      assert.equal(proof.accepts({ ...candidate, ...offer }), false);
    }
    assert.equal(cold(false), null);
    const noTeam = JSON.parse(JSON.stringify(current).replaceAll(".x264-Crew.", "."));
    assert.equal(coldSource(publication(noTeam), noTeam, "en", from, next, null,
      { width: 3840, height: 2160 }, true, "Harbour"), null);
    assert.equal(cold(true, { ...current, url: current.url + "?signature=2" }), null);
    const pick = (...items) => coldPick(publication(...items), [group("a", candidate)], proof, 0, undefined, EMPTY_RELEASES, "");
    assert.equal(pick(candidate), candidate);
    assert.equal(pick(candidate, { ...candidate, url: candidate.url + "?file=other" }), undefined);
    assert.equal(pick(candidate, { ...candidate, url: candidate.url.replace("/files/", "/mirror/") }), undefined);
    for (const url of [
      candidate.url.replace("media.invalid", "other.invalid"), candidate.url.replace("Crew", "Else"),
      candidate.url.replace("/files/", "/proxy/"), candidate.url.replace("https:", "http:"),
      candidate.url + "?file=other", candidate.url + "#segment", "https://media.invalid/stream",
    ]) assert.equal(proof.accepts({ ...candidate, url }), false, url);
    for (const hint of [{ videoSize: 0 }, { videoHash: "invalid" }, { bingeGroup: "different" }]) {
      assert.equal(proof.accepts({ ...candidate, behaviorHints: { ...candidate.behaviorHints, ...hint } }), false);
    }
    assert.equal(proof.accepts(directNews(3, ext)), false);
    assert.equal(proof.accepts(directNews(2, "mkv")), false);
    const alternative = JSON.parse(JSON.stringify(candidate).replaceAll("S01E02.", "S01E02.Other."));
    assert.equal(proof.accepts(alternative), true);
    assert.equal(coldPick(publication(candidate, alternative), [group("a", candidate, alternative)], proof,
      0, undefined, EMPTY_RELEASES, ""), candidate, "another independently admitted file does not cancel this one");
  }
});

test("a standalone track before the pack needs the exact episode file, even with a second matching add-on name", () => {
  const episode = { id: "next", season: 1, episode: 2 };
  const member = "Harbour.S01E02.2160p.WEB-DL.mkv";
  const pack = "Harbour.S01E01-E10";
  const candidate = row("A 2160p WEB-DL", {
    description: ["Audio: ENG", pack, member].join("\n"),
    behaviorHints: { filename: member, bingeGroup: "edition" },
  });
  const select = (v, target = episode) => bingePick([group("b", row("B 2160p BluRay")), group("a", v)],
    watched(3840, 2160), 0, undefined, EMPTY_RELEASES, "", target);
  assert.equal(select(candidate), candidate);
  for (const label of ["Audio: English", "Audio: 🇬🇧", "Audio: [ENG]", "Audio: en"]) {
    const good = { ...candidate, description: [pack, label, member].join("\n") };
    assert.equal(select(good), good, label);
  }
  assert.equal(select(candidate, null), undefined);
  assert.equal(select(candidate, { season: 1, episode: 3 }), undefined);
  assert.equal(select(candidate, { season: 2, episode: 2 }), undefined);
  assert.equal(select({ ...candidate, behaviorHints: { bingeGroup: "edition" } }), undefined);
  assert.equal(select({ ...candidate, url: "https://media.invalid/Harbour.S01E03.mkv" }), undefined);
  for (const title of ["Harbour S01E03", "Harbour 1x03", "🎧 Audio: Japanese", "Audio - Japanese / ENG",
    "Audio: UND", "Audio: ENG / JPN", "Audio: AAC 5.1 / JPN", "Subtitles: Japanese", "Trailer"]) {
    assert.equal(select({ ...candidate, title }), undefined, title);
  }
  for (const bad of ["Audio: Japanese / ENG", "Audio: ENG / UND", "Audio: ENG Commentary", "Audio: JPN", "ENG",
    "Subtitles: English", "Audio: en-US / ENG", "Audio: ENG\nAudio: Japanese"]) {
    assert.equal(select({ ...candidate, description: [bad, pack, member].join("\n") }), undefined, bad);
  }
  for (const bad of ["Harbour.S01E03-E10", "Other.S01E01-E10", "Harbour.S02E01-E10", "Harbour.S01E03",
    "Harbour.S01E01-E10\nHarbour.S01E03", "Harbour.S01E03-E01"]) {
    assert.equal(select({ ...candidate, description: ["Audio: ENG", bad, member].join("\n") }), undefined, bad);
  }
  for (const file of ["Harbour.S01E02-E03.mkv", "Harbour.S01E02.Sample.mkv", "Harbour.S01E02E03.mkv",
    "Other.S01E02.2160p.WEB-DL.mkv", "Harbour.S01E02.JPN.2160p.WEB-DL.mkv"]) {
    assert.equal(select({ ...candidate, behaviorHints: { ...candidate.behaviorHints, filename: file },
      description: ["Audio: ENG", pack, file].join("\n") }), undefined, file);
  }
});

test("common codec and bitrate fields preserve a separately proven episode language", () => {
  for (const description of ["Audio: AAC 2.0 128 kbps", "Audio: EAC3 5.1", "English Audio 5.1", "Audio: DTS-HD MA 7.1"]) {
    const stream = row("A 2160p English WEB-DL", { description });
    assert.equal(bingePick([group("a", stream)], watched(), 0, undefined, EMPTY_RELEASES, "",
      { season: 1, episode: 2 }), stream, description);
  }
});

test("neither a labelled track nor a technical language badge can override contrary episode evidence", () => {
  const file = "Harbour.S01E02.2160p.WEB-DL.mkv";
  for (const [member, title, url, description] of [
    [file.replace("E02", "E02_E03")],
    [file.replace("E02", "E02.E03")],
    [file.replace("E02", "E02 - 03")],
    [file.replace("E02", "E03")],
    [file.replace("E02", "E03"), "", undefined, "English"],
    [file, "Language: Tamil"],
    [file, "Language: Japanese", undefined, file],
    [file, "Languages: ENG / JPN", undefined, file],
    [file, "Language: UND"],
    [file, "Audio: AAC 2.0 128 kbps / JPN"],
    [file, "", "https://media.invalid/Harbour.S01.E03.2160p.mkv"],
    [file, "", "https://media.invalid/S01E03/" + file],
    [file, "", "https://media.invalid/Harbour.Episode.03.2160p.mkv"],
  ]) {
    for (const name of ["A 2160p WEB-DL", "A 2160p English WEB-DL"]) {
      const stream = row(name, { title, url: url ?? "https://media.invalid/next",
        behaviorHints: { filename: member, bingeGroup: "edition" },
        description: description ?? ["Audio: ENG", "Harbour.S01E01-E10", member].join("\n") });
      assert.equal(bingePick([group("a", stream)], watched(), 0, undefined, EMPTY_RELEASES, "",
        { season: 1, episode: 2 }), undefined, [name, member, title, url].join(" / "));
    }
  }
});

test("blank and non-string release evidence never anchors the next episode", () => {
  for (const bingeGroup of [null, "", "   ", 5, {}]) {
    assert.equal(proof(row("A 1080p", { behaviorHints: { bingeGroup } })), null);
  }
});

test("a copied row and ambiguous installations never inherit source identity", () => {
  const stream = row("A 1080p");
  const entry = { transportUrl: "a", addonName: "Fixture", streams: [stream] };
  assert.equal(sourceAnchor([entry], { ...stream }, "en"), null);
  assert.equal(sourceAnchor([entry, entry], stream, "en"), null);
  assert.equal(sourceAnchor([entry, { ...entry, transportUrl: "b" }], stream, "en"), null);
  assert.equal(pick([group("a", stream), group("a", row("A 2160p"))]), undefined);
});

test("the next episode is prepared at forty percent, or ninety seconds into a stream with no length", () => {
  assert.equal(timing.PREPARE_FRACTION, 0.4);
  assert.equal(timing.preparationDue(39.9, 100), false);
  assert.equal(timing.preparationDue(40, 100), true);
  assert.equal(timing.preparationDue(89, Number.NaN), false);
  for (const duration of [Number.NaN, Infinity, 0]) assert.equal(timing.preparationDue(90, duration), true);
  assert.equal(timing.preparationDue(Number.NaN, 100), false);
  assert.equal(timing.preparationDue(-1, 100), false);
});

test("near the credits there is one more chance: the last hundred seconds, or five minutes into a stream with no length", () => {
  assert.equal(timing.nearCredits(899, 1000), false);
  assert.equal(timing.nearCredits(900, 1000), true);
  assert.equal(timing.nearCredits(299, Infinity), false);
  assert.equal(timing.nearCredits(300, Number.NaN), true);
  assert.equal(timing.nearCredits(Number.NaN, 1000), false);
});

test("a prepared next episode is used for thirty minutes, and never when the clock has gone back", () => {
  const minutes = 60_000;
  assert.equal(timing.preparedFresh(0, 30 * minutes - 1), true);
  assert.equal(timing.preparedFresh(0, 30 * minutes), false);
  assert.equal(timing.preparedFresh(10 * minutes, 5 * minutes), false);
});

test("conflicting height, cache tier or incomplete cached identity cannot be ranked automatically", () => {
  const selected = watched();
  const streams = [
    row("2160p 720p"),
    row("1080p 1280x720"),
    row("1080p_720p"),
    row("1080p + 360p"),
    row("1080p 480i"),
    row("2160p cached"),
    row("2160p cached", { infoHash: "bad", fileIdx: 0 }),
    row("2160p instant", { infoHash: "a".repeat(40) }),
  ];
  assert.equal(pick([group("a", ...streams)], selected), undefined);
  for (const stream of streams.slice(-2)) assert.equal(proof(stream), null);
});

test("negative or ambiguous evidence wins over an apparent cache or audio tag", () => {
  for (const text of ["not cached", "not instant", "not-yet-cached", "uncached ⚡", "cache miss", "noncached", "non-cached", "cached ❌", "cached Tamil Dubbed"]) {
    const candidate = row("1080p English " + text, { infoHash: "a".repeat(40), fileIdx: 0 });
    assert.equal(proof(candidate), null, text);
  }
});

for (const name of ["1080p English subbed", "1080p English hardsubs", "1080p English + HIN",
  "1080p English + JPN", "Hindi Dubbed 1080p English", "1080p English cached [false]", "1080p English cached (false)"]) {
  test("automatic admission rejects ambiguous evidence in " + name, () => {
    const candidate = row(name, { description: "" });
    assert.equal(proof(candidate), null);
    assert.equal(pick([group("a", candidate)]), undefined);
  });
}

test("matching English and ENG declarations remain eligible", () => {
  const candidate = row("1080p English + ENG", { description: "" });
  assert.equal(pick([group("a", candidate)]), candidate.name);
});

test("open video only inside the last six minutes of a playing episode with a known end", () => {
  assert.equal(timing.preloadDue(1139.99, 1500), false);
  assert.equal(timing.preloadDue(1140, 1500), true);
  assert.equal(timing.preloadDue(1200, 1500), true);
  assert.equal(timing.preloadDue(10, 300), true);
  for (const pair of [[0, 300], [1500, 1500], [1501, 1500], [-1, 12], [NaN, 200], [600, Infinity], [901, NaN], [4, 0]])
    assert.equal(timing.preloadDue(...pair), false);
});

for (const path of ["/api/v1/proxy/e.auth.$code/", "/api/v1/debrid/playback/key/-/$code/",
  "/dl/$code/", "/media/$code/"]) {
  const item = (n, code) => {
    const member = serviceFile(n,path.replace("$code",code) + "$file");
    member.behaviorHints.videoSize = 3_000_000_000;
    return member;
  };
  const left = "Zn0yuH16izMCGF3GMgYeSQ", right = "Avb9Xh9zR2caHlzL0TrgVb";
  const control = item(2,"FHBlQSm3");
  for (const shard of ["-S3-","_s08_","-S2019_","-S3_07-"]) {
    test("a random code cannot supply a season by itself (" + path + ", " + shard + ")", () => {
      const code = left + shard + right;
      assert.ok(serviceSelector(control)(item(3,code)));
      assert.ok(serviceSelector(item(2,code))(item(3,"FHBlQSm4")));
    });
  }
  for (const label of ["-S3-E3-","_S3_EP_03_","-S03-Episode-03-","-S03E03-","-S03.E03-", "-S3-EP.03-", "_S3_Episode+03_", "-S3_Ep=03-",
    "-S3-E4-","-S3E4-","-S3_EP4-","-2x04-","-E7-"]) {
    test("a random code keeps explicit episode labels (" + path + ", " + label + ")", () => {
      assert.equal(serviceSelector(control)(item(3,left + label + right)),undefined);
    });
  }
  test("a random code keeps readable season and file claims (" + path + ")", () => {
    const accepts = serviceSelector(control);
    for (const label of ["S03","Season-3","Harbour-S03-Complete","HarbourComplete-S03-FullSeason","AllFiles-S03-Full","ChapterList-S3-End","myProgramFiles-S3-A"]) {
      assert.equal(accepts(item(3,label)),undefined,label);
    }
    const next = item(3,left + "-S3-" + right);
    assert.equal(accepts({...next,description:"Season 3"}),undefined);
    assert.equal(accepts({...next,title:"Harbour S03E03"}),undefined);
    assert.equal(accepts({...next,url:next.url.replace("/Harbour","/Sample/Harbour")}),undefined);
    assert.equal(accepts({...next,url:next.url.replace("S02E03","S02E04")}),undefined);
    delete next.behaviorHints.videoSize;
    assert.equal(accepts(next),undefined);
  });
}

// A change of service route applies to this episode choice only. File renewals
// use the original membership check even after the player has advanced.
function namedRoute(n, kind = "direct", host = "origin") {
  const file = "Harbour.S01E0" + n + ".1080p.WEB-DL.H.264-Crew.mp4";
  const row = chapterFile(n,file);
  row.url = "https://" + host + ".invalid/" + (kind === "direct" ? "files/" : "api/v1/debrid/playback/config/-/FHBlQSm/") + file;
  delete row.behaviorHints.bingeGroup;
  return row;
}

for (const [action, n] of [["next",2],["drawer",3],["retry",1]]) {
  for (const variation of ["expected","unchanged host","one receipt","alternate installation","incomplete","duplicate source","ambiguous source",
    "invalid label height","inferior grade in file","reference episode","other service","other class","other filename",
    "other title","plain directory","encoded divider","credentials","conflicting group","no team","no prior team",
    "current no file","mismatched season","shared content hash","duplicate signature","positive signed","expired signed",
    "no prior frame","episode label only","country change","provider action","later fresh member"]) {
    test("only a distinct episode can change route (" + action + ", " + variation + ")", () => {
      const first = namedRoute(1,"playback"), row = namedRoute(n,"direct","elsewhere");
      const from = chapter(1), next = action === "retry" ? from : chapter(n);
      const source = {transportUrl:"a",addonName:"A",streams:[first]};
      const target = {transportUrl:"a",addonName:"A",streams:[row]};
      const rename = (item,a,b) => {
        item.url = item.url.replace(a,b);
        item.behaviorHints.filename = item.behaviorHints.filename.replace(a,b);
      };
      let title = "Harbour";
      switch (variation) {
        case "unchanged host": row.url = row.url.replace("elsewhere","origin"); break;
        case "one receipt": first.behaviorHints.videoHash = "1234567890abcdef"; break;
        case "alternate installation": target.transportUrl = "b"; break;
        case "incomplete": source.incompleteIdentity = true; break;
        case "duplicate source": source.streams.push({...first}); break;
        case "ambiguous source": source.streams.push({...first,behaviorHints:{filename:chapterName(3)}}); break;
        case "invalid label height": rename(row,"1080p","720p"); break;
        case "inferior grade in file": rename(row,"WEB-DL","WEBRip"); row.name += " WEB-DL"; break;
        case "reference episode": row.description = "Harbour.S01E09.1080p.WEB-DL.H.264-Crew.mp4"; break;
        case "other service": row.name = "[TB+] 1080p"; break;
        case "other class": row.name += " Usenet"; break;
        case "other filename": row.url = row.url.replace("Crew","Other"); break;
        case "other title": title = "Another"; break;
        case "plain directory": row.url = row.url.replace("files","s3"); break;
        case "encoded divider": row.url = row.url.replace("files","files%2fextra"); break;
        case "credentials": row.url = row.url.replace("elsewhere","viewer@elsewhere"); break;
        case "conflicting group": first.behaviorHints.bingeGroup = "other"; row.behaviorHints.bingeGroup = "edition"; break;
        case "no team": rename(row,"-Crew",""); break;
        case "no prior team": rename(first,"-Crew",""); break;
        case "current no file": delete first.behaviorHints.filename; first.url = "https://origin.invalid/123"; break;
        case "mismatched season": rename(row,"S01","S02"); break;
        case "shared content hash": first.behaviorHints.videoHash = row.behaviorHints.videoHash = "1111111111111111"; break;
        case "duplicate signature": target.streams.push({...row,url:row.url+"?sig=other"}); break;
        case "positive signed": row.url += "?sig=fresh"; break;
        case "expired signed": row.url += "?expires=1000000000"; break;
        case "episode label only": rename(row,"S01E","E"); break;
        case "country change": rename(row,"Harbour.","Harbour.UK."); break;
        case "provider action": row.url = row.url.replace("/files/","/proxy/"); break;
        case "later fresh member": target.streams.unshift(namedRoute(8)); break;
      }
      const frame = variation === "no prior frame" ? null : {width:1920,height:1080,language:"en"};
      const watched = episodeSource([source],first,"en",from,next,frame,null,action,title);
      const actual = watched && episodeSiblings([group(target.transportUrl,...target.streams)],watched,next,0,[],EMPTY_RELEASES,"",[target]);
      const expected = action !== "retry" && ["expected","unchanged host","one receipt","positive signed","duplicate source","later fresh member"].includes(variation);
      assert.deepEqual(actual ?? [],expected ? [row] : []);
      assert.equal(watched?.member?.(row,next),undefined,"the same-file renewal check cannot use the route change");
    });
  }
}


for (const mode of ["direct","Usenet"]) for (const shape of ["ordinary","current","next","other chapter","other episode","other season"]) {
  test("episode word on a directly named cold release (" + mode + ", " + shape + ")",async () => {
    const make = n => {
      const episode = (n === 2 && shape === "other episode") ? 3 : n;
      const season = (n === 2 && shape === "other season") ? 2 : 1;
      const word = n===2 && shape==="other chapter" ? "The.Last.Episode.1080." :
        shape=== (n===1 ? "current" : "next") ? "The.Last.Episode." : "";
      const file = "Harbour.S0"+season+"E0"+episode+"."+word+"2160p.WEB-DL.x264-Crew.mp4";
      return { name:mode === "direct" ? "Torrentio 2160p" : "Easynews 2160p",
        url:"https://media.invalid/files/"+file,description:file, behaviorHints:{ filename:file,videoSize:3_000_000_000,
          bingeGroup:mode === "direct" ? "torrentio|" + packHash : "edition" } };
    };
    const first=make(1),row=make(2);
    const listing = (...streams) => [{transportUrl:"a",addonName:"Installed",streams}];
    const cold = coldSource(listing(first),first,"en",chapter(1),chapter(2),null,{width:3840,height:2160},true,"Harbour");
    assert.equal(cold?.accepts(row) ?? false,["current","next","ordinary"].includes(shape));
  });
}

for(const height of ["240p","360i","480p","540i","576p","720i","1080p","1440i","2160p","4K","8K"]) {
  test("a supported height after an episode title is a picture ("+height+")",async () => {
    const {episodeFileFacts,matchesDirectFile,conflictingEpisode} = await import("./streamRanking.ts");
    const file="Harbour.S01E02.The.Last.Episode."+height+".WEB-DL.x264-Crew.mp4";
    const row=chapterFile(2,file);
    assert.ok(episodeFileFacts(row,chapter(2),file));
    assert.equal(matchesDirectFile(row,chapter(2),"renewal"),false,"renewal proof stays strict");
    assert.equal(conflictingEpisode(file,chapter(2)),true,"file query and active file policies stay strict");
  });
}

test("a picture title cannot supply or override a member number",async () => {
  const { episodeFileFacts, conflictingEpisode } = await import("./streamRanking.ts");
  for (const marker of ["Episode 1080 [1080p]","Ep 720","Ep 03","Episode 1080"]) {
    const id = Number(marker.match(/\d+/)[0]);
    assert.equal(conflictingEpisode(marker,chapter(id),true),false);
    assert.equal(conflictingEpisode(marker,chapter(2),true),true);
    assert.equal(episodeFileFacts({title:marker},chapter(2),chapterName(2)),null);
  }
  for (const contradicted of ["Episode.1080p","Ep.4K","S01.Episode.1080p","Episode.720i"]) {
    assert.equal(conflictingEpisode(contradicted,chapter(2),true),true);
    assert.equal(conflictingEpisode(chapterName(2)+"\n"+contradicted,chapter(2),true),true);
  }
});

for (const divider of ["/"," ┈➤ "," → "," • "," · "," | "," > "," » "," - "]) {
  test("an independent folder and its exact member keep both sets of claims (" + divider + ")", () => {
    const entry = (n,heading) => ({...chapterFile(n),description:heading + divider + chapterName(n)});
    const first = entry(1,"📂 " + chapterName(1).slice(0,-4));
    const other = chapterFile(2,chapterName(2).replace("Crew","Other"));
    for (const heading of [chapterName(2).slice(0,-4),"Harbour (2022) S01E02 1080p","S01E02","E02",
      "Harbour S01E01-E09","Harbour S01-S09 1080p","Harbour S01-S09/Season 1"]) {
      const right = entry(2,heading);
      assert.equal(recheck(first,[other,right],{title:"Harbour"})?.[0],right,heading);
    }
    for (const heading of ["Harbour S01E03","S02E02","E03","S01E03-E09","S01E02E03","S01E02/03",
      "Other Show S01E02","Harbour S01E02 720p","Trailer","Sample","Extras","Bonus","Preview",chapterName(3)]) {
      assert.deepEqual(recheck(chapterFile(1),[entry(2,heading)]),[],heading);
    }
  });
}
test("each parallel season range has to include the requested chapter", () => {
  const file = chapterFile(2);
  for (const second of ["S01-S09","S02-S09","S01-S09 S02E02"]) {
    const heading = "Harbour (2005) Season 1-9 " + second + " (1080p AMZN WEB-DL x265 HEVC 10bit AAC 5.1)";
    for (const suffix of ["","/" + chapterName(2),"\n" + chapterName(2)]) {
      const row = {...file,description:heading + suffix};
      assert.deepEqual(recheck(chapterFile(1),[row]), second === "S01-S09" ? [row] : [],heading);
    }
  }
});
test("country and series evidence survives a combined heading and filename", () => {
  const entry = (n,country) => ({...chapterFile(n),description:"📂 Harbour (" + country + ") ┈➤ " + chapterName(n)});
  const first = entry(1,"US"), right = entry(2,"US"), uk = entry(2,"UK");
  assert.deepEqual(recheck(first,[uk,right],{title:"Harbour"}),[right]);
  assert.deepEqual(recheck(chapterFile(1),[uk],{title:"Harbour (US)"}),[]);
});
for (const style of ["chapter","dash"]) {
  test("a folder or an absolute-numbered extra cannot compete with an episode (" + style + ")", () => {
    const file = n => style === "chapter" ? chapterName(n) : "[Crew] Harbour - 0" + n + " (1080p) [1234ABCD].mkv";
    const first = chapterFile(1,file(1)), clean = chapterFile(2,file(2));
    const marked = chapterFile(2,file(2),"r/b/" + encodeURIComponent(file(2)));
    for (const kind of ["Harbour OVA","Harbour Movie","Type: OVA","Specials","Featurettes","Harbour/Specials","NCOP"]) {
      for (const divider of ["/","\n"]) {
        marked.description = kind + divider + file(2);
        const extra = style === "dash" || divider === "/" || kind.includes("/");
        assert.deepEqual(recheck(first,[marked,clean]),extra ? [clean] : [clean,marked],kind);
        assert.deepEqual(recheck(first,[marked]),extra ? [] : [marked]);
      }
    }
    for (const label of ["Harbour","Harbour (TV)","Season 1","TorBox","Dark","Specials"]) {
      marked.description = label + "\n" + file(2);
      assert.equal(recheck(first,[marked,clean],{next:{...chapter(2),title:"Specials"}})?.[0],marked,label);
    }
  });
}
test("a numbered display heading cannot change the country, year or episode", () => {
  const next = {...chapter(2),released:"2026-02-05"};
  const check = description => recheck(chapterFile(1),[{...chapterFile(2),description}],{next,title:"Harbour (2022)"});
  for (const label of ["WEB-DL • ","1080p • WEB-DL • ","HEVC • ","5.1 • ","Crew • ","👥 12 • ","TorrentGalaxy | ",
    "⭐ 8.7 • Harbour ","2022 • ","2026 • ","TMDB: Harbour ","Series: Harbour ","Show: Harbour ",
    "Harbour (2022-2025) ","Harbour Complete ","Harbour (Apple TV+) "]) {
    assert.equal(check(label + "S01E02")?.length,1,label);
  }
  for (const label of ["Kitchen Show • ","24 • ","1923 • ","Dark | ","1080p • Kitchen Show ",
    "Series: Other Show ","Harbour (Other Show) "]) assert.equal(check(label + "S01E02")?.length,1,label);
  for (const label of ["Harbour UK ","Harbour (1980-1984) "]) {
    assert.deepEqual(check(label + "S01E02"),[],label);
  }
  assert.deepEqual(check("WEB-DL • S01E03"),[]);
});
test("an exact catalogue date can advance to a correctly numbered chapter of that show", () => {
  const [from,next] = [1,2].map(n => ({...chapter(n),released:"2026-03-" + (9+n)}));
  noteEpisodeNumbers("tt7",[from,next],[from,next]);
  const daily = day => chapterFile(2,chapterName(2).replace("S01E02","2026.03." + day + ".Guest"));
  for (const team of ["Crew","Other"]) {
    const right = chapterFile(2,chapterName(2).replace("Crew",team));
    assert.deepEqual(recheck(daily(10),[daily("09"),daily(27),chapterFile(3),chapterFile(2,chapterName(2).replace("S01","S02")),
      chapterFile(2,chapterName(2).replace("Harbour","Others")),right],{from,next,title:"Harbour"}),[right]);
  }
});
test("nearby heading years are compatible while named files and countries stay distinct", () => {
  const entry = (n,year) => ({...chapterFile(n),description:"Harbour (" + year + ") S01E0" + n});
  for (const year of [2021,2023,2024,1999]) {
    const candidate = entry(2,year);
    for (const title of ["Harbour","Harbour (2022)"]) {
      assert.deepEqual(recheck(entry(1,2022),[candidate],{title}),Math.abs(year-2022) === 1 ? [candidate] : [],title);
    }
  }
  const first = chapterFile(1), other = chapterFile(2,chapterName(2).replace("Crew","Other"));
  const year = chapterFile(2,chapterName(2).replace("Harbour","Harbour.2022")), clean = chapterFile(2);
  assert.deepEqual(recheck(first,[other,year,clean]),[clean,year,other]);
  assert.deepEqual(recheck(first,[year],{title:"Harbour (2021)"}),[year]);
  assert.deepEqual(recheck(first,[year],{title:"Harbour (2020)"}),[]);
});

function myAudioRows(series,video,rows,hideUnknownAudio = false) {
  const settings = { hideWords:"", requireWords:"", safetyFilter:"off", preferredAudioOnly:true, audioLang:"en" };
  return applyStreamFilters([{transportUrl:"a",addonName:"A",streams:rows}],settings,
    {hideUnknownAudio},undefined,undefined,{video,series})[0]?.streams ?? [];
}
for (const heading of ["S01.FRENCH","S01.GERMAN.AMZN","S01.iTA.WEB-DL","S01.TRUEFRENCH","Season 1 FRENCH",
  "S01.ENGLISH","S01.MULTi","S01.FRENCH.MULTi","S01.Subs.French","S01.GERMAN.Subtitles"]) {
  test("a season folder retains its audio through the picture label (" + heading + ")", () => {
    const first = chapterFile(1), clean = chapterFile(2);
    const other = chapterFile(2,chapterName(2).replace("Crew","Other"));
    const row = chapterFile(2,chapterName(2),"b/" + chapterName(2));
    const foreign = !/ENGLISH|MULTi|Sub/.test(heading);
    for (const join of ["\n","/"," ┈➤ "]) {
      row.description = "Harbour." + heading + ".1080p.WEB-DL.H264-Crew" + join + chapterName(2);
      assert.deepEqual(myAudioRows("Harbour",chapter(2),[row]),foreign ? [] : [row],join);
      assert.deepEqual(recheck(first,[row]),[row]);
      const result = recheck(first,[row,other,clean]);
      assert.equal(result[2],foreign ? row : other,join);
      if (!heading.includes("FRENCH.MULTi")) assert.equal(result[0],foreign ? clean : row,join);
    }
  });
}
test("the series and its own language tag are distinct before the chapter number", () => {
  const clean = chapterFile(2);
  const tagged = {...chapterFile(2,chapterName(2),"b/" + chapterName(2)),description:"Harbour ITA S01E02"};
  assert.deepEqual(myAudioRows("Harbour",chapter(2),[tagged]),[]);
  assert.deepEqual(recheck(chapterFile(1),[tagged,clean],{title:"Harbour"}),[clean,tagged]);
  tagged.description = "Other Show ITA S01E02";
  assert.deepEqual(recheck(chapterFile(1),[tagged]),[tagged]);
  tagged.description = "Other.Show.ITA.S01E02.1080p.mkv";
  assert.deepEqual(recheck(chapterFile(1),[tagged]),[]);
});
for (const [title,printed] of [["Who's Afraid of Big Ben?","Whos.Afraid.of.Big.Ben"],["Pan & Ben","Pan.and.Ben"],
  ["Señor Ben","Senor.Ben"],["Going Dutch (1)","Going.Dutch"],["Going Dutch Part 2","Going.Dutch"],
  ["The Emperor’s New Greek","The.Emperors.New.Greek"],["It's All Greek","Its.All.Greek"]]) {
  test("a normalized episode title cannot supply or conceal an audio track (" + title + ")", () => {
    const next = {...chapter(2),title};
    const entry = tag => releaseFile("Harbour","S01E02",printed + "." + tag);
    const exact = entry(""), french = entry("FRENCH."), english = entry("ENGLISH.");
    const rows = [french,exact,entry("GERMAN."),english,entry("iTALiAN.")];
    assert.deepEqual(myAudioRows("Harbour",next,rows),[exact,english]);
    assert.deepEqual(myAudioRows("Harbour",next,rows,true),[english]);
    const rival = chapterFile(2,chapterName(2).replace("Crew","Other"));
    assert.deepEqual(recheck(chapterFile(1),[french,rival,exact],{next,title:"Harbour"}),[exact,rival,french]);
  });
}
for (const [series,word] of [["The Turkish Detective","TURKISH"],["Greek","GREEK"],["Russian Doll","RUSSIAN"],
  ["Uncle Dutch","DUTCH"],["DAN DA DAN","DANISH"]]) {
  test("a repeated series name cannot supply or suppress a season language (" + series + ")", () => {
    const stem = series.replaceAll(" ","."), first = releaseFile(stem,"S01E01"), clean = releaseFile(stem,"S01E02");
    const marked = {...clean,url:clean.url.replace("invalid/","invalid/c/")};
    for (const join of ["/"," ┈➤ ","/Season 1/"]) {
      clean.description = stem + ".S01.1080p.WEB-DL" + join + clean.behaviorHints.filename;
      marked.description = stem + ".S01." + word + ".1080p.WEB-DL" + join + clean.behaviorHints.filename;
      assert.deepEqual(myAudioRows(series,chapter(2),[marked,clean]),[clean]);
      assert.deepEqual(recheck(first,[marked,clean],{title:series}),[clean,marked]);
    }
  });
}

for (const index of ["null","undefined","0","3"]) for (const label of ["[TB+] Torrentio","⚡ TorBox"]) {
  test("a ready resolver keeps the selected member at index " + index + " (" + label + ")", () => {
    const answer = (n,kind) => {
      const file = cachedTorbox(n).behaviorHints.filename;
      const stem = file.slice(0,-4);
      const shown = kind === "file" ? file : kind === "title" ? stem.replaceAll("."," ") + "[TGx]" : stem;
      return {...cachedTorbox(n,{index,inner:encodeURIComponent(shown),outer:encodeURIComponent(shown)}),
        name:label + " 1080p"};
    };
    for (const shape of ["file","stem",...(/\D/.test(index) ? ["title"] : [])]) {
      const first = answer(1,shape), next = answer(2,shape);
      const modified = (old,value) => ({...next,url:next.url.replace(old,value)});
      const wrong = [modified("E02","E03"),modified("Harbour","Another"),modified("Crew","Other"),
        modified("1080p","720p"),modified("%20","%2520"),modified("fixture","changed"),
        modified("media.invalid","another.invalid"),modified("2".repeat(40),"f".repeat(40)),
        {...next,url:next.url + "?redirect=true"},{...next,name:"[TB] 1080p"},{...next,name:"1080p"},
        {...next,name:"[RD+] 1080p"},{...next,name:"[TB+] uncached"},{...next,sources:["tracker"]}];
      assert.deepEqual(recheck(first,[...wrong,next]),[next],shape);
      assert.equal(recheck({...first,url:first.url.replace("Crew","Other")},[next]),null);
      assert.equal(preloadEpisodeFile(next,[]),false);
      const extension = next.url.replaceAll(encodeURIComponent(next.behaviorHints.filename).replace(".mp4",""),"Harbour%20S01E02.1080p.WEB-DL.HEVC-Crew.mkv%5BTGx%5D");
      if (shape === "stem") assert.deepEqual(recheck(first,[{...next,url:extension}]),[]);
    }
  });
}
for (const route of ["comet","number","pack","tb"]) {
  test("only the matching named service and its own query can hand off (" + route + ")", () => {
    const answer = (n,own = false) => {
      const file = chapterName(n);
      const tail = route === "comet" ? "/" + file : route === "pack" ? "/Harbour.S01.1080p.WEB-DL.HEVC-Crew" : "";
      const comet = "https://comet.invalid/cfg/playback/" + String(n).repeat(40) + "/0/1/1/" + n + tail + "?name=Harbour";
      const tb = "https://store-001.wnam.tb-cdn.io/dld/key" + n + "/" + file + "?token=fixture";
      const url = own ? "https://aggregate.invalid/api/v1/proxy/e.data.sign/" + file : route === "tb" ? tb : comet;
      return {...chapterFile(n),url,name:(route === "tb" ? "[TB+]" : "[RD+]") + " 1080p"};
    };
    const first = answer(1,true), right = answer(2);
    const wrong = [right.url + "&other=1",right.url + "&redirect=true",right.url + "&token=duplicate",
      right.url.replace("https:","http:"),right.url.replace("https://","https://user@"),
      right.url.replace(/^https:\/\/[^/]+/,"https://127.0.0.1")];
    if (route === "tb") wrong.push(right.url.replace("tb-cdn.io","other.invalid"),right.url.replace("Crew","Other"),right.url.split("?")[0]);
    else wrong.push(right.url.replace("/1/2","/2/2"),right.url.replace("/1/2","/1/3"),right.url.replace("name=Harbour","name=Other"),
      right.url.replace("name=Harbour","name=Harbour%2F"),right.url + "&name=Harbour",right.url.replace("name","filename"));
    if (route === "pack") wrong.push(right.url.replace("Harbour.S01","Other.S01"),right.url.replace("S01","S02"),
      right.url.replace("1080p","720p"),right.url.replace("Crew","Other"));
    assert.deepEqual(recheck(first,[...wrong.map(url => ({...right,url})),right]),[right]);
    assert.deepEqual(recheck(answer(1),[answer(2,true)]),[answer(2,true)]);
    assert.deepEqual(recheck(answer(1),[right]),[right]);
    if (route !== "tb") {
      if (route === "pack") {
        const abbreviated = {...right,url:right.url.replace("Harbour.S01.1080p.WEB-DL.HEVC-Crew","Harbour%20Season%201")};
        assert.deepEqual(recheck(first,[abbreviated]),[abbreviated]);
      }
      const query = {...right,url:right.url.replace("name=Harbour","name=" + chapterName(2))};
      assert.deepEqual(recheck(first,[query]),[query]);
    }
    assert.equal(preloadEpisodeFile(right,[]),false);
  });
}
for (const path of ["proxy/e.auth.$code","debrid/playback/cfg/-/$code"]) for (const sized of [false,true]) {
  test("only a new verified episode discounts a stray season at a code edge (" + path + ", " + sized + ")", () => {
    const named = (n,code) => {
      const file = chapterName(n);
      const row = chapterFile(n,file,"api/v1/" + path.replace("$code",code) + "/" + file);
      if (sized) row.behaviorHints.videoSize = 1_500_000_000;
      return row;
    };
    const first = named(1,"FHBlQSm"), next = named(2,"FHBlQSm");
    for (const code of ["S08-" + opaqueCode,opaqueCode + "_S08",opaqueCode + "-S08_","yH_s3_Njs"]) {
      const incoming = named(2,code);
      assert.deepEqual(recheck(first,[incoming],{title:"Harbour"}),[incoming],code);
      assert.deepEqual(recheck(named(1,code),[next],{title:"Harbour"}),[next],code);
      assert.equal(preloadEpisodeFile(incoming,[]),false);
      if (!sized) assert.deepEqual(recheck(first,[incoming],{title:"Another Show"}),[]);
      for (const description of ["S03","Sample","Harbour S01E03"]) {
        assert.deepEqual(recheck(first,[{...incoming,description}],{title:"Harbour"}),[]);
      }
    }
    for (const code of ["S03","S03-Complete","S03E02-" + opaqueCode,opaqueCode + "_S03-E03",
      opaqueCode + "_S03_Episode_03",opaqueCode + "-E03",opaqueCode + "-Season-3"]) {
      assert.deepEqual(recheck(first,[named(2,code)],{title:"Harbour"}),[],code);
    }
    if (!sized) assert.deepEqual(recheck(first,[named(2,"sample")],{title:"Harbour"}),[]);
    const row = named(2,"yH_s3_Njs");
    for (const field of ["filename","bingeGroup"]) {
      const changed = {...row,behaviorHints:{...row.behaviorHints}};
      delete changed.behaviorHints[field];
      assert.deepEqual(recheck(first,[changed],{title:"Harbour"}),[]);
    }
  });
}

for (const heading of ["[ED] ⚡ · S01E02","Some Index • S01E02","39.8 MB/s ∙ S01E02","Collector's Release S01E02",
  "Refreshed yesterday | Harbour S01E02","Harbour (Cable 83) S01E02","🌍 Release en attente • Harbour S01E02",
  "Harbour (2020–2026) S01E02","Harbour (2022) S01 & S02","Harbour Season 1 (S01)"]) {
  test("a proven member does not depend on the formatter vocabulary (" + heading + ")", () => {
    const first = chapterFile(1), entry = {...chapterFile(2),description:heading};
    const other = chapterFile(2,chapterName(2).replace("Crew","Other")), clean = chapterFile(2,chapterName(2),"b/" + chapterName(2));
    const check = rows => recheck(first,rows,{title:"Harbour (2022)"});
    assert.deepEqual(check([entry]),[entry]);
    assert.equal(check([other,entry])?.[0],entry);
    if (/Index|Collector|Cable|Refreshed/.test(heading)) assert.equal(check([entry,clean])?.[0],clean);
    entry.description = heading.replace("S01E02","S01E03");
    if (entry.description !== heading) assert.deepEqual(check([entry]),[]);
  });
}
test("matching edition years can occur inside a release run, never outside it", () => {
  const first = chapterFile(1), next = chapterFile(2);
  const check = heading => recheck(first,[{...next,description:heading}],{title:"Harbour (2022)"})?.length;
  for (const span of ["2019-2024","2020–2022","2021","2023"]) assert.equal(check("Harbour (" + span + ") Season 1"),1,span);
  for (const span of ["2018-2021","2023-2025","1999","2024"]) assert.equal(check("Harbour (" + span + ") S01E02"),0,span);
});
test("the catalogue, watched file and watched heading all contribute edition evidence", () => {
  const heading = (n,region) => ({...chapterFile(n),description:"Harbour " + region + " S01E0" + n});
  for (const region of ["UK","DE","FR","PL","AU","BR"]) {
    const first = heading(1,region), right = heading(2,region), other = heading(2,"US");
    assert.deepEqual(recheck(first,[other,right],{title:"Harbour"}),[right],region);
    assert.deepEqual(recheck(chapterFile(1),[right],{title:"Harbour (US)"}),["UK","AU"].includes(region) ? [] : [right],region);
  }
  const first = chapterFile(1,chapterName(1).replace("Harbour","Harbour.US"));
  const right = chapterFile(2,chapterName(2).replace("Harbour","Harbour.US"));
  right.title = "Harbour (2022) S01E02";
  assert.deepEqual(recheck(first,[right],{title:"Harbour (US)"}),[right]);
});
test("display labels do not neutralize real member, path and quality conflicts", () => {
  const first = chapterFile(1);
  for (const text of ["Harbour S02E02","Harbour S01E03","S01E02/03","Name S02E02 1080p","Folder: Other Show S01E02",
    "Other.Show.S01E02.1080p.WEB-DL-Other.mkv","Other.Show.S01E02","Harbour 720p S01E02","Sample","Trailer"]) {
    assert.deepEqual(recheck(first,[{...chapterFile(2),description:text}]),[],text);
  }
  const hidden = chapterFile(2,chapterName(2),"Other%20Show%20S01E02/" + chapterName(2));
  assert.deepEqual(recheck(first,[hidden]),[]);
  const bare = "S01E02.mkv";
  assert.deepEqual(recheck(first,[{...chapterFile(2,bare),description:"Other Show S01E02"}],{title:"Harbour"}),[]);
});
test("a bare display role cannot disguise an anime special or a supplemental folder", () => {
  const file = n => "[Crew] Harbour - 0" + n + " (1080p) [1234ABCD].mkv";
  for (const name of [file,chapterName]) {
    const first = chapterFile(1,name(1)), clean = chapterFile(2,name(2));
    const marked = chapterFile(2,name(2),"mirror/" + encodeURIComponent(name(2)));
    for (const tag of ["OVA","ONA","Movie","Special","Featurettes","NCOP","NCED"]) {
      marked.description = tag + "/" + name(2);
      assert.deepEqual(recheck(first,[marked,clean]),[clean],tag);
      assert.deepEqual(recheck(first,[marked]),[],tag);
      assert.deepEqual(recheck(first,[marked],{next:{...chapter(2),title:tag}}),[marked],tag);
    }
  }
});
test("a country stated only by an incoming file must be independently corroborated", () => {
  const neutral = chapterFile(1), uk = n => releaseFile("Harbour.UK","S01E0" + n);
  assert.deepEqual(recheck(neutral,[uk(2)],{title:"Harbour"}),[]);
  assert.deepEqual(recheck(uk(1),[chapterFile(2)],{title:"Harbour"}),[]);
  assert.deepEqual(recheck(uk(1),[uk(2)],{title:"Harbour"}),[uk(2)]);
  assert.deepEqual(recheck(neutral,[uk(2)],{title:"Harbour (UK)"}),[uk(2)]);
  assert.deepEqual(recheck({...neutral,description:"Harbour UK S01"},[uk(2)],{title:"Harbour"}),[uk(2)]);
});

for (const marker of ["Interview","Interviews","Inside.the.Episode","Previously.On","REPACK.Interview",
  "Half.Loop.Interview","Teaser","Promo","Bloopers","Sneak.Peek","Making.Of","Extra.REPACK",
  "Trailer.REPACK","Preview.PROPER.HDR","1080p.WEB-DL.Interview","1080p.WEB-DL.Half.Loop.Inside.the.Episode"]) {
  test("a competing supplement cannot outrank the full episode (" + marker + ")", () => {
    const first = chapterFile(1), clean = chapterFile(2), other = chapterFile(2,chapterName(2).replace("Crew","Other"));
    const extra = chapterFile(2,chapterName(2).replace("1080p.WEB-DL",marker.includes("1080p") ? marker : marker + ".1080p.WEB-DL"));
    const next = {...chapter(2),title:"Half Loop"};
    for (const season of [1.4,14]) {
      first.behaviorHints.videoSize = season * 1e9;
      clean.behaviorHints.videoSize = 1_400_000_000;
      extra.behaviorHints.videoSize = 300_000_000;
      other.behaviorHints.videoSize = 14_000_000_000;
      assert.equal(recheck(first,[extra,other,clean],{next})?.[0],clean,marker);
      assert.equal(recheck(first,[other,extra],{next})?.[0],other,marker);
    }
  });
}
for (const role of ["Inside the Episode","The Interview","Previously On","Recap","Teaser","Making Of","Interview"]) {
  test("a real catalogue title remains the preferred full episode (" + role + ")", () => {
    const first = chapterFile(1), other = chapterFile(2,chapterName(2).replace("Crew","Other"));
    const file = releaseFile("Harbour","S01E02",role.replaceAll(" ",".") + ".");
    const next = {...chapter(2),title:role};
    assert.equal(recheck(first,[other,file],{next})?.[0],file);
    if (/^Inside|^The Interview|^Previously On/.test(role)) assert.deepEqual(recheck(first,[file]),[file]);
  });
}
test("a technical team credit, subtitle label or show name cannot identify a supplement", () => {
  for (const [name,tag,team] of [["Interview","", "Crew"],["Harbour","", "Interview"],["Harbour","Subs.Interview.", "Crew"]]) {
    const make = (n,credit) => chapterFile(n,chapterName(n).replace("Harbour",name).replace("HEVC",tag + "HEVC").replace("Crew",credit));
    const file = make(2,team);
    assert.equal(recheck(make(1,team),[make(2,"Other"),file])?.[0],file);
  }
});
test("a translated title and a competing clip require different evidence", () => {
  const make = (team,tag="") => chapterFile(2,chapterName(2).replace("Crew",team).replace("1080p",tag+"1080p"));
  const first = chapterFile(1), title = make("Crew","Previously.On.REPACK."), other = make("Other"), own = make("Crew");
  const next = {...chapter(2),title:"Was bisher geschah"};
  assert.equal(recheck(first,[other,title],{next})?.[0],title);
  assert.equal(recheck(first,[title,own,other],{next})?.[0],own);
  for (const row of [first,title,own,other]) row.behaviorHints.videoSize = 1_400_000_000;
  assert.equal(recheck(first,[other,title],{next})?.[0],title);
  title.behaviorHints.videoSize = 300_000_000;
  assert.equal(recheck(first,[title,other],{next})?.[0],other);
  assert.equal(recheck(first,[title,other],{next:{...next,title:"Previously On"}})?.[0],title);
  assert.deepEqual(recheck(first,[title],{next}),[title]);
});

for (const [series, stem] of [["Russian Doll","Russian.Doll"],["The Turkish Detective","The.Turkish.Detective"],
  ["Turkish Detective","The.Turkish.Detective"],["Dan Da Dan","Dandadan"],["The Dan's Danish","The.Dans.Danish"],
  ["Greek","Greek"],["French & Saunders","French.and.Saunders"],["Uncle Ben","Uncle.Ben"]]) {
  test("the series name is not an audio tag in a separate listing field (" + series + ")", () => {
    const make = (n,team="Crew") => chapterFile(n,chapterName(n).replace("Harbour",stem).replace("Crew",team));
    const first = make(1), incoming = make(2), other = make(2,"Other");
    for (const label of ["🎬 " + series, "Title: " + series + "\nSeason: 1\nEpisode: 2", series + " • Season 1 • Episode 2",
      series + " (S01 • E02)",series + " | S01 | E02",series + " S01E02 • " + series]) {
      incoming.description = label;
      assert.deepEqual(myAudioRows(series,chapter(2),[incoming]),[incoming],label);
      assert.equal(recheck(first,[other,incoming],{title:series})?.[0],incoming,label);
      incoming.description += "\nAudio: Japanese";
      assert.deepEqual(myAudioRows(series,chapter(2),[incoming]),[],label);
      assert.equal(recheck(first,[other,incoming],{title:series})?.[0],other,label);
    }
  });
}
test("an explicit language stays a language even if the show has that name", () => {
  const file = releaseFile("Greek","S01E02");
  for (const description of ["Audio: Greek", "Languages: Greek", "Greek S01E02\nAudio: Greek", "🔊 Greek"]) {
    assert.deepEqual(myAudioRows("Greek",chapter(2),[{...file,description}]),[],description);
  }
});
for (const language of ["FRENCH","GERMAN","ITA","TRUEFRENCH"]) {
  test("a pack range and a bracketed audio tag survive a season heading (" + language + ")", () => {
    const first = chapterFile(1), full = chapterFile(2), clean = chapterFile(2,chapterName(2),"mirror/" + chapterName(2));
    const other = releaseFile("Harbour","S01E02").behaviorHints.filename.replace("Crew","Other");
    const fallback = chapterFile(2,other);
    for (const label of ["[" + language + "] Harbour S01 1080p WEB-DL","www.site.org - [" + language + "] Harbour S01 1080p",
      "Harbour.S01E01-E09." + language + ".1080p.WEB-DL","Harbour.S01-S03." + language + ".1080p.WEB-DL"]) {
      full.description = label + "\n" + chapterName(2);
      assert.deepEqual(myAudioRows("Harbour",chapter(2),[full]),[],label);
      assert.deepEqual(recheck(first,[full]),[full],label);
      assert.equal(recheck(first,[full,fallback,clean])?.[0],clean,label);
      assert.equal(recheck(first,[full,fallback])?.[0],fallback,label);
      full.description += "\nAudio: English";
      assert.deepEqual(myAudioRows("Harbour",chapter(2),[full]),[full],label);
    }
  });
}
test("a bracketed team credit or an unknown badge is not an audio claim", () => {
  for (const text of ["[ED]","[DB]","[PP]","[Crew]","[US]"]) {
    const row = {...chapterFile(2),description:text + " Harbour S01 1080p WEB-DL"};
    assert.deepEqual(myAudioRows("Harbour",chapter(2),[row]),[row],text);
    assert.deepEqual(recheck(chapterFile(1),[row]),[row],text);
  }
});

for (const text of ["S 12 L 3","💾 1.44 GB S 31","Includes extras","Preview available",
  "Harbour S01 1080p Bonus Content","Harbour S01E02 + Extras","💾 1.4 GB 📦 12 GB (S01 + Extras)",
  "S01-S03","Harbour (Season 1 - 4)","Harbour S1-4E1-35 of 35 [1080p]"]) {
  test("a label beside a printed file is not a separate season or video (" + text + ")", () => {
    const next = chapterFile(2), clean = chapterFile(2,chapterName(2),"b/" + chapterName(2));
    const desc = text.startsWith("S 12") || /💾|Includes|available/.test(text) ? chapterName(2) + "\n" + text : text + "\n" + chapterName(2);
    const offer = {...next,description:desc};
    assert.deepEqual(recheck(chapterFile(1),[offer]),[offer]);
    for (const contradiction of ["S02","S02-S04","Harbour S01E03","Bonus","Harbour S01E02 Trailer","Harbour S01E02 Sample","Harbour S01E02 Behind.the.Scenes"]) {
      assert.deepEqual(recheck(chapterFile(1),[{...offer,description:desc + "\n" + contradiction},clean]),[clean],contradiction);
    }
  });
}
for (const decoration of ["Broadcast","Season 1","Kitchen Show","TV"]) {
  test("a plain alternative from the same subtitling team wins over a repeated heading (" + decoration + ")", () => {
    const make = (n, letter) => chapterFile(n,"[Crew] Harbour - 0" + n + " (1080p) [" + letter + "BCD1234].mkv");
    const entry = make(2,"C"), plain = make(2,"A");
    entry.description = decoration + "\n" + entry.behaviorHints.filename;
    assert.deepEqual(recheck(make(1,"A"),[entry]),[entry]);
    assert.equal(recheck(make(1,"A"),[entry,plain])?.[0],plain);
  });
}
for (const marker of ["Interview","Inside.the.Episode"]) {
  test("a small hyphenated supplement before the team ranks behind the full episode (" + marker + ")", () => {
    const first = chapterFile(1), full = chapterFile(2);
    const clip = chapterFile(2,chapterName(2).replace("-Crew","-" + marker + "-Crew"));
    first.behaviorHints.videoSize = full.behaviorHints.videoSize = 1_400_000_000;
    clip.behaviorHints.videoSize = 300_000_000;
    assert.equal(recheck(first,[clip,full])?.[0],full);
    const credited = n => chapterFile(n,chapterName(n).replace("-Crew","-Interview"));
    const watch = credited(1), file = credited(2), other = chapterFile(2);
    watch.behaviorHints.videoSize = other.behaviorHints.videoSize = 1_400_000_000;
    file.behaviorHints.videoSize = 300_000_000;
    assert.equal(recheck(watch,[file,other])?.[0],file);
  });
}
test("catalogue title cannot turn its own matching episode into a low quality release", () => {
  const first = chapterFile(1), file = releaseFile("Harbour","S01E02","Cam.");
  const next = {...chapter(2),title:"Cam"};
  assert.deepEqual(recheck(first,[file],{next}),[file]);
  assert.deepEqual(recheck(first,[file]),[]);
  for (const wrong of [{...file,name:"CAM 1080p"}, {...file,title:"480p"}, releaseFile("Harbour","S01E02","Cam.CAM.")]) {
    assert.deepEqual(recheck(first,[wrong],{next}),[]);
  }
});
test("compact cached service badges still require explicit instant evidence", () => {
  const answer = (n,label) => ({...cachedTorbox(n),name:label + " 1080p"});
  for (const mark of ["TB⚡","[TB⚡]"]) {
    const first = answer(1,mark), right = answer(2,mark);
    const wrong = ["TB","[TB]","notTB⚡","TB⚡ uncached","[RD+] TB⚡","⚡"].map(label => answer(2,label));
    assert.deepEqual(recheck(first,[...wrong,right]),[right]);
    assert.equal(preloadEpisodeFile(right,[]),false);
  }
});

for (const heading of ["Harbour (Season 1 - 4)","Harbour S01-S09","Harbour S1-9E1-201 of 201",
  "Порт / Harbour / S1-9E1-201 of 201 [WEB-DL 1080p]"]) {
  test("a multi-season pack has to cover the selected intervening chapter (" + heading + ")", () => {
    const make = (n,heading) => {
      const file = chapterName(n).replace("S01","S03");
      return {...chapterFile(n,file),description:heading + (heading.startsWith("Порт") ? "\n" + file : "")};
    };
    const first = make(1,heading), right = make(2,heading);
    const check = (rows) => recheck(first,rows,{from:chapter(1,3),next:chapter(2,3),title:"Harbour"});
    assert.deepEqual(check([right]),[right]);
    for (const conflict of ["Harbour (Season 1 - 2)","Harbour S4-9E1-201","Harbour S1-9E4-201 of 201",
      "Harbour S1-9E1-201 S04E02","Harbour S01-S09 S02E02","Harbour (Season 1 - 4) S04", "S01E01/S01E03"]) {
      assert.deepEqual(check([make(2,conflict),right]),[right],conflict);
    }
  });
}
test("an absolute number cannot introduce an uncorroborated edition year", () => {
  const file = (n,year="") => chapterFile(n,"[Crew] Harbour" + year + " - 0" + n + " (1080p) [ABCD1234].mkv");
  const plain = file(2), dated = file(2," 2024");
  assert.deepEqual(recheck(file(1),[dated]),[]);
  assert.deepEqual(recheck(file(1),[dated,plain]),[plain]);
  assert.deepEqual(recheck(file(1),[dated],{title:"Harbour (2024)"}),[dated]);
  assert.deepEqual(recheck(file(1," 2024"),[dated]),[dated]);
  assert.deepEqual(recheck(file(1," 2023"),[dated]),[dated]);
  assert.deepEqual(recheck(file(1," 2022"),[dated]),[]);
});
test("a separate low quality source folder cannot inherit the picture label of its file", () => {
  const first = chapterFile(1), clean = chapterFile(2);
  for (const divider of ["/","\n"," → "]) {
    const marked = {...clean,description:"CAM" + divider + chapterName(2)};
    assert.deepEqual(recheck(first,[marked]),[],divider);
    assert.deepEqual(recheck(first,[{...marked,description:"Cambridge" + divider + chapterName(2)}])?.length,1);
  }
});

const spokenLabels = {
  Dutch:"nl", Polish:"pl", Turkish:"tr", Swedish:"sv", Norwegian:"no", Finnish:"fi", Hebrew:"he",
  Vietnamese:"vi", Indonesian:"id", Croatian:"hr", Serbian:"sr", Bulgarian:"bg", Slovak:"sk", Icelandic:"is",
  Telugu:"te", Malayalam:"ml", Kannada:"kn", Bengali:"bn", Flemish:"nl", VF2:"fr"
};
for (const [label,language] of Object.entries(spokenLabels)) {
  for (const position of ["before","after"]) {
    test("a spoken label " + position + " the picture prioritizes the language heard (" + label + ")", () => {
      const make = tag => chapterFile(2,chapterName(2).replace("1080p",position === "before" ? tag + ".1080p" : "1080p." + tag));
      const first = chapterFile(1), plain = chapterFile(2), stated = make(label), mixed = make("MULTi." + label);
      const foreign = make("French" === label || language === "fr" ? "Dutch" : "French");
      const preferred = {...chapter(2),title:"Half Loop"};
      const choose = (rows,code="en") => recheck(first,rows,{title:"Harbour",next:preferred,language:code});
      const my = (rows,code) => applyStreamFilters([{transportUrl:"a",addonName:"A",streams:rows}],
        {hideWords:"",requireWords:"",safetyFilter:"off",preferredAudioOnly:true,audioLang:code},
        {},undefined,undefined,{video:preferred,series:"Harbour"})[0]?.streams ?? [];
      assert.deepEqual(choose([stated,plain]),[plain,stated],"fallback");
      assert.deepEqual(choose([stated]),[stated],"last copy");
      assert.equal(choose([plain,stated],language)?.[0],stated,"heard");
      assert.deepEqual(my([stated,mixed,plain],"en"),[mixed,plain],"My audio");
      assert.deepEqual(my([foreign,mixed,stated,plain],language),[mixed,stated,plain],"own language");
      for (const caption of ["Subs." + label,"Captions." + label,label + ".Subtitles"]) {
        const item = make(caption);
        assert.deepEqual(my([item],"en"),[item],caption);
        assert.deepEqual(choose([item,stated]),[item,stated],caption);
      }
    });
  }
  test("the series, episode or credited team may spell a language (" + label + ")", () => {
    const series = label + " Harbour", title = label + " Lake";
    const next = {...chapter(2),title};
    const stem = chapterName(2).replace("Harbour",label + ".Harbour").replace("1080p",label + ".Lake.1080p");
    const named = chapterFile(2,stem);
    assert.deepEqual(myAudioRows(series,next,[named]),[named],"catalogue");
    const team = n => chapterFile(n,chapterName(n).replace("Crew",label));
    const row = team(2);
    assert.deepEqual(myAudioRows("Harbour",next,[row]),[row],"team");
    const english = {...team(2),url:row.url.replace("invalid/","invalid/b/"),description:"Audio: English"};
    assert.equal(recheck(team(1),[row,english],{language:"en"})?.[0],english,"actual dialogue");
    const tagged = chapterFile(2,stem.replace("HEVC",label + ".HEVC"));
    assert.deepEqual(myAudioRows(series,next,[tagged]),[],"separate real label");
  });
}
for (const tag of ["VOSTFR","NORDiC"]) {
  test("a subtitle or region alone cannot supply or defeat speech (" + tag + ")", () => {
    const make = label => chapterFile(2,chapterName(2).replace("HEVC",label + ".HEVC"));
    const item = make(tag), foreign = make("Dutch." + tag), french = make("French");
    const next = chapter(2);
    assert.deepEqual(myAudioRows("Harbour",next,[foreign,item]),[item]);
    assert.deepEqual(recheck(chapterFile(1),[foreign,item]),[item,foreign]);
    assert.equal(recheck(chapterFile(1),[item,french],{language:"fr"})?.[0],french);
  });
}

for (const [word,code] of [["Dutch","nl"],["Hebrew","he"],["VF2","fr"]]) {
  test("two strict filters distinguish a primary main track from captions and the team (" + word + ")", () => {
    const make = tag => chapterFile(2,chapterName(2).replace("1080p",tag + ".1080p"));
    const spoken = make(word), multi = make(word + ".MULTi");
    const subs = make("Captions." + word), other = make("English"), clean = chapterFile(2);
    const team = chapterFile(2,chapterName(2).replace("Crew",word));
    const all = [spoken,multi,subs,other,team,clean];
    const strict = language => applyStreamFilters([{transportUrl:"a",addonName:"A",streams:all}],
      {hideWords:"",requireWords:"",safetyFilter:"off",preferredAudioOnly:true,audioLang:language},
      {hideUnknownAudio:true},undefined,undefined,{video:chapter(2),series:"Harbour"})[0]?.streams ?? [];
    assert.deepEqual(strict(code),[spoken,multi],"the stated language");
    assert.deepEqual(strict("en"),[multi,other],"English or mixed");
  });
}
for (const [label,code] of [["Dutch","nl"],["Hebrew","he"],["VF2","fr"]]) {
  test("an episode credit does not mask dialogue in its filename (" + label + ")", () => {
    const tech = word => chapterFile(2,chapterName(2).replace("HEVC",word + ".HEVC"));
    const row = tech(label), mixed = tech(label + ".English");
    const first = chapterFile(1), plain = chapterFile(2);
    for (const where of ["name","description"]) {
      const badge = {...row,[where]:where === "name" ? "[RD+] 1080p English" : "1080p English"};
      const dual = {...mixed,[where]:badge[where]};
      assert.deepEqual(myAudioRows("Harbour",chapter(2),[badge,dual]),[dual],where);
      assert.deepEqual(recheck(first,[badge,plain]),[plain,badge],where);
      assert.equal(recheck(first,[plain,badge],{language:code})?.[0],badge,where);
    }
  });
}

for (const [catalogue,fileTitle] of [["Money Heist","La Casa De Papel"],["Lupin","Les Aventures De Lupin"]]) {
  test("a translated heading can repeat both verified names without supplying dialogue (" + catalogue + ")", () => {
    const make = n => chapterFile(n,chapterName(n).replace("Harbour",fileTitle.replaceAll(" ",".")));
    const first = make(1), next = chapter(2);
    const check = (item,allow=false) => {
      const watched = episodeSource([{transportUrl:"a",streams:[first]}],first,"en",chapter(1),next,
        {width:1920,height:1080,language:"en"},null,"next",catalogue,"tt7",allow);
      return episodeSiblings([group("a",item)],watched,next,0,[],EMPTY_RELEASES,"");
    };
    for (const heading of [fileTitle + " AKA " + catalogue,catalogue + " • " + fileTitle,
      fileTitle + " (" + catalogue + ")",fileTitle + " aka " + catalogue]) {
      const row = make(2);
      row.description = heading + " S01\n" + row.behaviorHints.filename;
      assert.deepEqual(myAudioRows(catalogue,next,[row]),[row],heading);
      assert.deepEqual(check(row),[row],heading);
      const foreign = {...row,description:row.description + "\nAudio: German"};
      assert.deepEqual(myAudioRows(catalogue,next,[foreign]),[],heading);
      assert.deepEqual(check(foreign),[],heading);
      assert.deepEqual(check(foreign,true),[foreign],heading);
      assert.deepEqual(check({...row,description:heading + " S02"}),[],heading);
    }
  });
}

for (const tag of ["DUAL","MULTi"]) {
  test("a rotating named upload may add or remove a mixed-audio tag before the codec (" + tag + ")", () => {
    const make = (n,audio,team="NTb",media="WEB-DL",codec="H.264") => {
      const file = ["Example","S01E0" + n,"1080p",media,audio,codec + "-" + team,"mkv"].filter(Boolean).join(".");
      const row = chapterFile(n,file,"dl/a" + n + "b/" + file);
      row.name = "[TB⚡] Comet 1080p";
      row.description = file;
      row.behaviorHints.bingeGroup = "comet|torbox|" + String(n).repeat(40);
      return row;
    };
    const first = make(1), mixed = make(2,tag), plain = make(2), english = make(2,"English");
    const rejected = [make(3,tag),make(2,tag,"Other"),make(2,tag,"NTb","WEBRip"),
      make(2,tag,"NTb","WEB-DL","H.265"),make(2,"Extended." + tag),
      {...mixed,name:"[RD+] Comet 1080p"},{...mixed,behaviorHints:{...mixed.behaviorHints,bingeGroup:"comet|rd|" + "2".repeat(40)}}];
    assert.deepEqual(recheck(first,[mixed],{title:"Example"}),[mixed]);
    assert.deepEqual(recheck(first,[mixed],{title:"Example",language:""}),[mixed]);
    assert.deepEqual(recheck(make(1,tag),[plain],{title:"Example"}),[plain]);
    const french = make(2,"French");
    assert.deepEqual(recheck(first,[french,mixed,english],{title:"Example"}),[english,mixed,french]);
    for (const item of rejected) assert.deepEqual(recheck(first,[item],{title:"Example"}),[]);
    assert.deepEqual(myAudioRows("Example",chapter(2),[mixed,french]),[mixed]);
  });
}

for (const release of ["edition","torrentio|" + packHash]) {
  test("cached TorBox cannot switch a single-file upload to another chapter (" + release.split("|")[0] + ")", () => {
    const make = (n,index,digest=packHash) => cachedTorbox(n,{index,digest,
      group:release === "edition" ? release : "torrentio|" + digest});
    for (const prior of ["null","undefined","0","3"]) for (const index of ["null","undefined","0","7"]) {
      const first = make(1,prior), same = make(2,index), other = make(2,index,"a".repeat(40));
      const indexed = /^\d+$/.test(prior) && /^\d+$/.test(index);
      assert.deepEqual(recheck(first,[same]),indexed ? [same] : [],prior + " to " + index);
      if (!indexed) assert.deepEqual(recheck(first,[same,other]),[other]);
      assert.deepEqual(recheck(first,[other]),[other]);
    }
    const episode = chapter(1), original = make(1,"null"), renewed = make(1,"undefined");
    const source = episodeSource([{transportUrl:"a",streams:[original]}],original,"en",episode,episode,
      {width:1920,height:1080,language:"en"},null,"retry","Harbour");
    assert.deepEqual(episodeSiblings([group("a",renewed)],source,episode,0,[],EMPTY_RELEASES,""),[renewed]);
  });
}

for (const store of ["AMZN","NF","WEB-DL","DDP5.1","AAC","10bit","SDR","DV","H.264","EAC3.5.1","HEVC.HDR10","HD","iNTERNAL","MAX"]) for (const asFile of [false,true]) {
  test("a spoken language before a store and resolution is still explicit (" + store + ", file=" + asFile + ")", () => {
    const make = tag => {
      const tail = tag + "." + store + ".1080p";
      const row = chapterFile(2,chapterName(2).replace("1080p",asFile ? tail : "1080p"));
      if (!asFile) row.description = "Harbour S01E02 " + tail + " ┈➤ " + row.behaviorHints.filename;
      return row;
    };
    const first = chapterFile(1), foreign = make("FRENCH"), unknown = chapterFile(2,chapterName(2),"other/" + chapterName(2));
    const captions = make("Subtitles.French"), mixed = make("MULTi.FRENCH");
    const choose = (rows,next=chapter(2)) => recheck(first,rows,{title:"Harbour",next});
    assert.deepEqual(myAudioRows("Harbour",chapter(2),[foreign,mixed,captions,unknown]),[mixed,captions,unknown]);
    assert.deepEqual(choose([foreign,unknown]),[unknown,foreign]);
    assert.deepEqual(choose([foreign]),[foreign]);
    const titled = {...chapter(2),title:"French"};
    assert.deepEqual(myAudioRows("Harbour",titled,[foreign]),[foreign]);
    assert.deepEqual(myAudioRows("Harbour",titled,[{...foreign,description:"Audio: French"}]),[]);
  });
}

for (const phrase of ["Big.Ben","Uncle.Ben","Going.Dutch","Double.Dutch","Good.Dutch","My.Pol",
  "Tel","Ben","Mar","Kan","Pan","Mal","French.Max","The.Spanish"]) {
  test("a chapter phrase before the picture is not an isolated audio tag (" + phrase + ")", () => {
    const named = chapterFile(2,chapterName(2).replace("1080p",phrase + ".1080p"));
    const other = chapterFile(2,chapterName(2).replace("Crew","Other"));
    const audio = {...named,description:"Audio: Dutch"}, next = chapter(2);
    assert.deepEqual(myAudioRows("Harbour",next,[named,audio]),[named]);
    assert.deepEqual(recheck(chapterFile(1),[other,named]),[named,other]);
    assert.deepEqual(recheck(chapterFile(1),[audio,other]),[other,audio]);
    const catalogued = {...next,title:phrase.replaceAll("."," ")};
    assert.deepEqual(myAudioRows("Harbour",catalogued,[named]),[named]);
    assert.deepEqual(myAudioRows("Harbour",catalogued,[chapterFile(2,named.behaviorHints.filename.replace("1080p","FRENCH.1080p"))]),[]);
  });
}
for (const [tag,title] of [["Half.Loop.FRENCH",""],["Half.Loop.French","Half Loop"],["Dutch",""],
  ["Half.Loop.Dutch","Half Loop"],["FRENCH.MAX",""],["ITA",""],["English.Dutch",""]]) {
  test("verified or independently marked language after chapter words (" + tag + ")", () => {
    const row = chapterFile(2,chapterName(2).replace("1080p",tag + ".1080p"));
    const expected = tag === "English.Dutch" ? [row] : [];
    assert.deepEqual(myAudioRows("Harbour",{...chapter(2),title},[row]),expected);
  });
}

for (const position of ["before","after"]) {
  test("GERMAN.DL marks two tracks without naming the second (" + position + ")", () => {
    const make = tag => chapterFile(2,chapterName(2).replace("1080p",position === "before" ? tag + ".1080p" : "1080p." + tag));
    const first = chapterFile(1), mixed = make("GERMAN.DL"), german = make("GERMAN.WEB-DL"), english = make("English");
    const other = chapterFile(2,chapterName(2).replace("Crew","Other"));
    assert.deepEqual(recheck(first,[other,mixed]),[mixed,other]);
    assert.equal(recheck(first,[mixed,english])[0],english);
    assert.equal(recheck(first,[mixed,german],{language:"de"})[0],german);
    assert.deepEqual(myAudioRows("Harbour",chapter(2),[german,mixed,make("French.DL")]),[mixed]);
    assert.deepEqual(myAudioRows("Harbour",chapter(2),[make("GERMAN.WEB.DL")]),[]);
  });
}

const fixtureGroup = (streams, transportUrl = "a") => ({ transportUrl, addonName:"Provider", streams });
function advanceChoice(first, rows, { from = chapter(1), next = chapter(2), title = "Harbour", previous = [fixtureGroup([first])],
  original = [fixtureGroup(rows)], settings = {}, action = "next" } = {}) {
  const source = episodeSource(previous, first, "en", from, next,
    { width:1920, height:1080, language:"en" }, null, action, title, "tt7", !settings.preferredAudioOnly);
  if (!source) return [];
  const filtered = applyStreamFilters([fixtureGroup(rows)], { hideWords:"", requireWords:"", safetyFilter:"off", audioLang:"en", ...settings },
    {},undefined,undefined,{video:next,series:title});
  return episodeSiblings(filtered.map(g=>group(g.transportUrl,...g.streams)),source,next,0,[],EMPTY_RELEASES,"",original);
}

test("a watched team keeps its own count ahead of a catalogue collision, including depth and audio after the codec", () => {
  const g = "a|1080p|web|en", show = "Naruto Shippuden";
  const make = (filename, bingeGroup = g) => ({ name:"[TB+] 1080p", url:"https://cdn.invalid/play/" +
    [...filename + bingeGroup].reduce((hash,c) => (hash*31 + c.charCodeAt(0)) >>> 0,123456789),
    behaviorHints:{ filename, bingeGroup, videoSize:711482194 } });
  const from = chapter(1,7), next = chapter(2,7), failures = [];
  noteEpisodeNumbers("tt7",[from,next],[from,next]);
  for (const tail of ["1080p.WEBRip.AV1.10bit.Opus.2.0-TeamOne.mkv", "1080p.BluRay.x265.10bit.AAC.2.0-TeamOne.mkv",
    "1080p.WEB-DL.AAC2.0.H.264-TeamOne.mkv", "1080p.AV1.Opus.mkv", "1080p.WEBRip.HEVC.FLAC.2.0.mkv"]) {
    for (const [shape,n] of [[i=>"Naruto.Shippuden."+i+".",143],
      [i=>"Naruto.Shippuden."+i+(i%2 ? ".Dawn." : ".The.Long.Night."),143],
      [i=>"Naruto.Shippuden.S07E"+i+".",143], [i=>"Naruto.Shippuden.S08E"+i+".",20],
      [i=>"Naruto.Shippuden.E"+i+".",143], [i=>"Naruto Shippuden - "+i+" - ",143]]) {
      const watched = make(shape(n)+tail), want = make(shape(n+1)+tail);
      const otherCount = make(shape(n+1)+"1080p.WEB-DL.H.264-Other.mkv");
      const otherLabel = make("Naruto.Shippuden.S07E02.1080p.WEB-DL.H.264-Other.mkv");
      const third = make("Naruto.Shippuden.S07E02.1080p.BluRay.x265.10bit.Opus.5.1-Third.mkv");
      const sameTeam = make("Naruto.Shippuden.S07E02."+tail);
      for (const rows of [[otherCount,otherLabel,third,watched,want],[sameTeam,watched,want]]) {
        const actual = advanceChoice(watched,rows,{title:show,from,next});
        if (actual[0] !== want) failures.push([shape(n),tail,rows.length,actual[0]?.behaviorHints.filename]);
      }
    }
  }

  assert.deepEqual(failures,[]);
});

test("compact HDTV chapters and day-first dates keep catalogue coordinates", () => {
  for (const [title,from,next,first,wrong,right] of [
    ["Example",chapter(1),chapter(2),"101","103","102"],
    ["Example",chapter(12),chapter(1,2),"112","202","201"],
    ["Late Show",chapter(40,10),chapter(41,10),"05 12 2024","04 12 2024","12 12 2024"],
  ]) {
    noteEpisodeNumbers("tt7",[from,next],[from,next]);
    const row = tag => chapterFile(1, title === "Example" ? "example."+tag+".hdtv-team.mkv" : "Late Show "+tag+" 1080p.mkv");
    const selected = row(right);
    assert.deepEqual(advanceChoice(row(first),[row(wrong),selected],{title,from,next}),[selected]);
  }
});

test("an alternate cached copy can change source grade but cannot fall below the decoded picture", () => {
  const make = (episode, height, tail, group) => {
    const filename = "Harbour.S01E0" + episode + "." + height + "p." + tail + ".mkv";
    const hash = group.charAt(0).repeat(40);
    return { name:"[TB+] Torrentio\n1080p", url:"https://media.invalid/resolve/torbox/config/" + hash + "/null/" + episode + "/" + filename,
      behaviorHints:{ filename, bingeGroup:group, videoSize:711000000 + episode } };
  };
  for (const height of [720,1080]) {
    const from = chapter(1), next = chapter(2), first = make(1, height, "BluRay.H264-Team", "edition");
    const source = episodeSource([fixtureGroup([first])], first, "en", from, next,
      { width:height === 720 ? 1280 : 1920, height, language:"en" }, null, "next", "Harbour", "tt7");
    assert.ok(source);
    const pick = rows => episodeSiblings([group("a", ...rows)], source, next, 0, [], EMPTY_RELEASES, "", [fixtureGroup(rows)]);
    for (const [size, tail] of [[height,"WEBRip.x265-Other"], [height,"HDTV.x264"], [height,"WEB-DL"],
      [height,"GERMAN.DL.x264-Other"], [height,"MULTi.x264-Other"], [2160,"WEB-DL.H.265-Other"]]) {
      const other = make(2, size, tail, "backup");
      assert.deepEqual(pick([other]), [other], tail);
      const preferred = make(2, height, "BluRay.H264-Team", "edition");
      assert.deepEqual(pick([other, preferred]), [preferred]);
      assert.deepEqual(pick([{ ...other, url:other.url.replace("config/", "different/") }]), []);
    }
    for (const [size, tail] of [[height,"French.WEB-DL-Other"], [height,"Featurette.WEB-DL-Other"],
      [height,"Sample.WEB-DL-Other"], [height === 720 ? 480 : 720,"WEB-DL-Other"]])
      assert.deepEqual(pick([make(2,size,tail,"backup")]), [], tail);
  }
});

test("a running count keeps a season or featurette out of the way of a verified alternate", () => {
  const next = chapter(4,2), from = chapter(3,2);
  const make = (stem, team = "Crew", release = "edition") => {
    const row = chapterFile(1,stem+".1080p.WEB-DL.AV1-"+team+".mp4");
    row.behaviorHints.bingeGroup=release;
    row.behaviorHints.videoSize=1200000000;
    return row;
  };
  const right = make("Harbour.S02E04","Other","backup");
  const failures = [];
  for (const style of ["Harbour.S02E03","Harbour.S01E29","Harbour.S02E29","Harbour - 29","Harbour.29","Harbour.E29","Harbour.S03E08"]) {
    const watched = make(style);
    noteEpisodeNumbers("tt7",[from,next],[from,next]);
    const pick = rows => advanceChoice(watched,rows,{from,next});
    const alone = pick([right]);
    if (alone[0] !== right) failures.push([style,"alternate alone",alone.length]);
    for (const suffix of ["S02","S02.Featurette","S00.Special","S01","Season.2","S02.Complete","S02.Whole.Season","Featurette","S02E04.Featurette","S02E04.Bonus","Complete"]) {
      const decoy = make("Harbour."+suffix);
      const chosen = pick([decoy,right]);
      if (chosen[0] !== right) failures.push([style,suffix,chosen[0]===decoy?"decoy":"none"]);
    }
  }
  assert.deepEqual(failures, []);
});

test("resolver coordinates follow the catalogue while a measured file keeps its running count", () => {
  const from = chapter(1, 7), next = chapter(2, 7);
  noteEpisodeNumbers("tt7", [from, next], [from, next]);
  const layouts = [
    (h,i,n) => "/resolve/torbox/encodedkey/" + h + "/null/" + i,
    (h,i,n) => "/config/playback/" + h + "/0/" + i + "/7/" + n,
    (h,i,n) => "/streaming_provider/config/playback/torbox/" + h + "/7/" + n,
    (h,i,n) => "/stremio/torz/config/_/strem/tt7:7:" + n + "/tb/" + h + "/" + i,
    (h,i) => "/api/v1/debrid/playback/" + h + "/" + h,
    h => "/play/" + h,
  ];
  for (const [index, layout] of layouts.entries()) {
    const make = (number, episode, path = episode, options = {}) => {
      const filename = "Harbour." + number + ".1080p." + (options.tail ?? "WEB-DL.AV1-Crew") + ".mkv";
      const hash = String(options.selector ?? episode).repeat(40);
      return { name:index === 4 ? "⚡ 1080p" : "[TB+] Torrentio\n1080p", description:"📄 " + filename + "\n💾 678.5 MB",
        url:"https://cdn.invalid" + layout(hash, 20 + (options.selector ?? episode), path) + "/" + encodeURIComponent(filename),
        behaviorHints:{ filename, videoSize:711000000 + episode, bingeGroup:options.release ?? "edition" } };
    };
    const first = make("143", 1), right = make("144", 2);
    const pick = (rows, settings = {}, action = "next") => advanceChoice(first, rows, { from, next, settings, action });
    const reserve = make("S07E02", 2, 2, { selector:4, release:"backup", tail:"BluRay.x265-Other" });
    for (const action of ["next", "drawer"]) {
      assert.deepEqual(pick([first, make("145", 2, 2, { selector:3 }), right], {}, action), [right], String(index));
      assert.deepEqual(pick([reserve], {}, action), [reserve], String(index));
      assert.deepEqual(pick([reserve, right], {}, action), [right], String(index));
    }
    const moved = { ...right, url:right.url.replace("cdn.invalid", "elsewhere.invalid") };
    assert.deepEqual(pick([moved]), [moved], "same installation and team " + index);
    assert.deepEqual(pick([moved], {}, "drawer"), [moved], "drawer " + index);
    for (const original of [[fixtureGroup([moved],"other")],[{ ...fixtureGroup([moved]), incompleteIdentity:true }]])
      assert.deepEqual(advanceChoice(first,[moved],{ from,next,original }),[]);
    for (const wrong of [first, make("145", 2), make("143", 2), { ...right, url:first.url },
      { ...moved, name:"[RD+] 1080p" }, { ...moved, url:moved.url.replace("https://", "https://user@") },
      { ...moved, behaviorHints:{ ...moved.behaviorHints, proxyHeaders:{ request:{ Referer:"https://cdn.invalid/" } } } },
      JSON.parse(JSON.stringify(right).replaceAll("Harbour", "Rival")),
      { ...right, behaviorHints:{ ...right.behaviorHints, filename:first.behaviorHints.filename } },
      { ...reserve, name:"Uncached 1080p" }, { ...reserve, infoHash:"c".repeat(40), fileIdx:1 },
      { ...reserve, url:reserve.url.replace("cdn.invalid", "elsewhere.invalid") },
      make("S07E03", 2, 2, { release:"backup" }), make("S08E02", 2, 2, { release:"backup" }),
      make("S07E02", 2, 2, { release:"backup", tail:"FRENCH.WEB-DL.AV1-Other" })])
      assert.deepEqual(pick([wrong]), [], String(index));
    if (index <= 3) {
      const changed = moved.url.replace(/encodedkey|config/,"different");
      assert.deepEqual(pick([{ ...moved, url:changed }]),[], "other resolver account " + index);
    }
    if (index === 0 || index >= 4) {
      const replay = make("144", 2, 2, { selector:1 });
      assert.deepEqual(pick([{ ...replay, url:replay.url.replace("cdn.invalid","elsewhere.invalid") }]),[]);
    }
    if (index >= 1 && index <= 3) assert.deepEqual(pick([make("144", 2, 3)]), []);
    if (index >= 4) assert.deepEqual(pick([make("144", 2, 2, { selector:1 })]), []);
    assert.deepEqual(pick([reserve], { hideWords:"bluray" }), []);
    assert.deepEqual(pick([reserve], { preferredAudioOnly:true }), []);
    assert.deepEqual(advanceChoice(first, [reserve], { from, next, original:[fixtureGroup([reserve], "other")] }), []);
    const child = episodeSource([fixtureGroup([first])], first, "en", from, next,
      { width:1920, height:1080, language:"en" }, null, "next", "Harbour", "tt7", true, false, true);
    assert.equal(child?.member?.(reserve, next, undefined, "advance"), undefined);
  }
});

function runningSeason() {
  const all = [32,21,18,17,24,31,8].flatMap((size, i) => Array.from({length:size}, (_, n) => chapter(n + 1, i + 1)));
  noteEpisodeNumbers("tt7",all,all);
  return { from:all[144], next:all[145] };
}

test("the next measured file still has ordinary proof when the running counter misses the name", () => {
  const options = runningSeason();
  const make = filename => ({ name:"[TB+] 1080p", description:filename, url:"https://media.invalid/" + encodeURIComponent(filename),
    behaviorHints:{ filename, bingeGroup:"x|1080p|web", videoSize:711482194 } });
  const watched = make("[SubsPlease] Harbour - 145 (1080p) [ABCD1234].mkv");
  for (const file of ["[SubsPlease] Harbour - 146v2 (1080p) [ABCD1234].mkv",
    "[Judas] Harbour - 146 - 100 Days.mkv", "[Kametsu] Harbour - 146 (BD 1080p HEVC FLAC) [ABCD1234].mkv",
    "[Judas] Harbour S7 - 03 (1080p).mkv"]) {
    const next = make(file);
    const wrong = make(file.replace("146","147").replace(" - 03"," - 04"));
    assert.deepEqual(advanceChoice(watched,[wrong,next],options),[next],file);
    assert.deepEqual(advanceChoice(watched,[wrong],options),[],file);
  }
});

test("Comet and MediaFusion keep catalogue selectors for a differently numbered season", () => {
  const options = runningSeason();
  for (const kind of ["comet","indexed","fusion"]) {
    const make = (n, slot) => {
      const filename = "Harbour." + n + ".1080p.WEB-DL.H.264-Crew.mkv";
      const path = kind === "fusion" ? "fusion.invalid/streaming_provider/cfg/playback/realdebrid/" + packHash :
        "comet.invalid/cfg/playback/" + packHash + "/" + n;
      return { name:kind === "fusion" ? "MediaFusion RD ⚡ 1080p" : "[RD⚡] Comet 1080p", description:filename,
        url:"https://" + path + "/7/" + slot + (kind === "indexed" ? "/" + filename : ""),
        behaviorHints:{ filename, bingeGroup:kind === "fusion" ? "MediaFusion-1080p-" + packHash : "comet|realdebrid|" + packHash,
          videoSize:711482194 + n } };
    };
    const next = make(146,3);
    assert.deepEqual(advanceChoice(make(145,2),[next],options),[next],kind);
    assert.deepEqual(advanceChoice(make(145,2),[make(146,4)],options),[],kind);
    assert.deepEqual(advanceChoice(make(145,3),[next],options),[],kind);
  }
});

test("a changed download host keeps a measured team within its service or installed add-on", () => {
  const { from, next } = runningSeason();
  const make = (n, badge, path) => {
    const filename = "[SubsPlease] Harbour - " + n + " (1080p) [ABCD1234].mkv";
    return { name:badge + " 1080p", description:filename, url:"https://" + path.replace("$file",encodeURIComponent(filename)),
      behaviorHints:{ filename, bingeGroup:"x|1080p|web", videoSize:711482194 + n } };
  };
  for (const [badge, route] of [["[AD+]","abNc.debrid.it/dl/SyntheticN87/$file"],
    ["[PM+]","cdnN.energycdn.com/dl/SyntheticN87/999/0/code.01/$file"],
    ["[TB+]","store-00N.wnam.tb-cdn.io/dld/SyntheticN87?token=syntheticN"]]) {
    const item = (n,s) => make(n,badge,route.replaceAll("N",s));
    const right = item(146,"2");
    assert.deepEqual(advanceChoice(item(145,"1"),[item(147,"3"),right],{ from,next }),[right],badge);
    assert.deepEqual(advanceChoice(item(145,"1"),[item(147,"3")],{ from,next }),[],badge);
  }
  const first = make(145,"⚡","a.example.com/api/v1/debrid/playback/tok145en/c0de145/145/$file");
  const right = make(146,"⚡","b.example.com/api/v1/debrid/playback/tok146en/c0de146/146/$file");
  const base = "https://owner.invalid/manifest.json";
  function pick(start, row, owner = base, target = base) {
    const source = episodeSource([fixtureGroup([start],owner)],start,"en",from,next,
      { width:1920, height:1080, language:"en" },null,"next","Harbour","tt7",true);
    return source ? episodeSiblings([group(target,row)],source,next,0,[],EMPTY_RELEASES,"",[fixtureGroup([row],target)]) : [];
  }
  assert.deepEqual(pick(first,right),[right]);
  assert.deepEqual(pick(first,right,base,"https://other.invalid/manifest.json"),[]);
  assert.deepEqual(pick(first,right,"a","a"),[right]);
  assert.deepEqual(pick(first,right,"",""),[]);
  const headers = item => ({ ...item, behaviorHints:{ ...item.behaviorHints, proxyHeaders:{ request:{ Referer:"https://owner.invalid/" } } } });
  assert.deepEqual(pick(headers(first),headers(right)),[]);
});

test("an alternate dash team needs the exact pack and catalogue position, and waits behind the watched team", () => {
  const { from, next } = runningSeason();
  const member = n => "[SubsPlease] Harbour - " + n + " (1080p).mkv";
  for (const [name,group,route] of [
    ["[RD+] Torrentio", "torrentio|" + packHash, n => "torrentio.strem.fun/resolve/realdebrid/key/" + packHash + "/null/" + n],
    ["[RD⚡] Comet", "comet|realdebrid|" + packHash, n => "comet.invalid/key/playback/" + packHash + "/0/" + n + "/7/" + (n - 143)],
    ["[AD+]", "x|1080p|web", n => "ab" + n + "c.debrid.it/dl/Synthetic" + n],
    ["[PM+]", "x|1080p|web", n => "cdn" + n + ".energycdn.com/dl/Synthetic" + n + "/999/0/code.01"],
  ]) {
    const make = (n, filename) => ({ name:name + " 1080p", description:filename,
      url:"https://" + route(n) + "/" + encodeURIComponent(filename),
      behaviorHints:{ filename, bingeGroup:group, videoSize:711482194 + n } });
    const first = make(145,member(145)), right = make(146,member(146));
    const select = (rows, settings = {}) => advanceChoice(first,rows,{ from,next,settings });
    for (const file of ["[Kametsu] Harbour - 146 (BD 1080p HEVC FLAC).mkv","[Judas] Harbour S7 - 03 (1080p).mkv"]) {
      const other = make(146,file);
      assert.deepEqual(select([other]),[other],name);
      assert.deepEqual(select([make(146,file.replace("146","147").replace("03","04"))]),[],name);
      assert.deepEqual(select([other],{preferredAudioOnly:true}),[],name);
      assert.deepEqual(select([{ ...other,name:"[TB+] 1080p" }]),[],name);
      assert.deepEqual(select([{ ...other,behaviorHints:{ ...other.behaviorHints,bingeGroup:"unrelated" } }]),[],name);
      if (group.includes(packHash)) {
        assert.deepEqual(select([{ ...other,url:other.url.replace(packHash,"d".repeat(40)) }]),[]);
        const moved = { ...right,url:right.url.replace(/^https:\/\/[^/]+/,"https://fresh.invalid") };
        assert.deepEqual(select([moved]),[moved]);
        assert.deepEqual(select([{ ...moved,name:"[TB+] 1080p" }]),[]);
        assert.deepEqual(select([{ ...moved,url:moved.url.replace("/key/","/different/") }]),[]);
      } else assert.deepEqual(select([other,right]),[right]);
    }
  }
});

test("two Torrentio cache services can list one pack member without masking a replay", () => {
  const all = [24,24].flatMap((size,i) => Array.from({length:size},(_,n) => chapter(n + 1,i + 1)));
  noteEpisodeNumbers("tt7",all,all);
  const make = (n, slot, service) => {
    const filename = "Harbour." + n + ".1080p.WEB-DL.H.264-Crew.mkv";
    return { name:(service === "torbox" ? "[TB+]" : "[RD+]") + " Torrentio\n1080p", title:filename + "\n👤 90 💾 711 MB ⚙️ NyaaSi",
      url:"https://torrentio.strem.fun/resolve/" + service + "/X/" + packHash + "/null/" + slot + "/" + filename,
      behaviorHints:{ filename, bingeGroup:"torrentio|" + packHash, videoSize:711482194 } };
  };
  const pair = (n, slot) => ["realdebrid","torbox"].map(service => make(n,slot,service));
  const first = pair(27,27), rows = pair(28,28);
  const options = { from:all[26], next:all[27], previous:[fixtureGroup(first)] };
  assert.equal(advanceChoice(first[0],rows,options)[0],rows[0]);
  assert.deepEqual(advanceChoice(first[0],pair(28,27),options),[]);
  const conflict = { ...rows[0], url:rows[0].url.replace("/X/","/Y/") };
  assert.deepEqual(advanceChoice(first[0],[rows[0],conflict],options),[]);
});

test("the watched file identifies a running count for the adjacent episode", () => {
  const g = "a|1080p|web|en", other = "a|1080p|bluray|en", show = "Naruto Shippuden";
  const make = (filename, bingeGroup = g) => ({ name:"[TB+] 1080p", url:"https://cdn.invalid/play/" +
    [...filename + bingeGroup].reduce((hash,c) => (hash*31 + c.charCodeAt(0)) >>> 0,123456789),
    behaviorHints:{ filename, bingeGroup, videoSize:711482194 } });
  const noise = Array.from({length:20},(_,i)=>make("Other.Show.Naming." + i + ".1080p.mkv","x|" + i));
  const pad = n => String(n).padStart(2,"0");
  const first = chapter(1,7), second = chapter(2,7), failures = [];
  let total = 0;
  function check(label, watched, rows, want, title = show, from = first, next = second) {
    const list = [from,next];
    noteEpisodeNumbers("tt7",list,list);
    const choice = advanceChoice(make(watched),want ? [...rows,...noise] : rows,{title,from,next});
    const got = choice[0]?.behaviorHints.filename;
    if (got !== want) failures.push([label,got,want]);
    total++;
  }
  function follow(label, name, n = 143, ...args) {
    const a = name(n), b = name(n+1), d = name(n+2), p = name(n-1);
    check(label+" alone",a,[make(b)],b,...args);
    check(label+" among others",a,[make(d),make(p),make(a),make(b)],b,...args);
    check(label+" only others",a,[make(d),make(p)],undefined,...args);
  }
  const dash = n => '[Team] Naruto Shippuden - '+n+' (1080p AV1).mkv';
  const dots = n => 'Naruto.Shippuden.'+n+'.1080p.WEB-DL.AV1-Team.mkv';
  const e = n => 'Naruto.Shippuden.E'+n+'.1080p.AV1-Team.mkv';
  const season = (s,n) => 'Naruto.Shippuden.S0'+s+'E'+pad(n)+'.1080p.WEB.AV1-Team.mkv';
  const alt = n => season(8,n);
  follow("dash",dash);
  follow("dash title",n=>'Naruto Shippuden - '+n+' - Some Title '+(n%7===0?"A":"B")+'.mkv');
  follow("dots",dots);
  follow("spaces",n=>'Naruto Shippuden '+n+' 1080p AV1 Opus.mkv');
  follow("underscore",n=>'[Team]_Naruto_Shippuden_'+n+'_[1080p].mkv');
  follow("E",e);
  follow("Ep",n=>'Naruto Shippuden Ep '+n+' 1080p AV1.mkv');
  follow("Episode",n=>'Naruto Shippuden Episode '+n+' [1080p].mkv');
  follow("number first",n=>n+' - Naruto Shippuden [1080p AV1].mkv');
  follow("number only",n=>n+'.mkv');
  follow("other spelling",n=>'[Team] Naruto Shippuuden - '+n+' [1080p].mkv');
  follow("local season",n=>season(7,n));
  follow("season one",n=>season(1,n));
  follow("other season",alt,20);
  follow("both numbers",n=>'Naruto Shippuden - S07E'+pad(n-142)+' ('+n+') [1080p AV1].mkv');
  follow("season end",dash,142,show,chapter(31,6),chapter(1,7));
  follow("other season end",alt,20,show,chapter(31,6),chapter(1,7));
  const old = ["Naruto",chapter(1,2),chapter(2,2)];
  follow("old dash",n=>'[Team] Naruto - '+n+' (1080p AV1).mkv',58,...old);
  follow("old season",n=>'Naruto.S01E'+n+'.1080p.WEB.AV1-Team.mkv',58,...old);
  follow("old zero",n=>'Naruto - 0'+pad(n)+' [1080p AV1].mkv',58,...old);
  const local = ["Naruto",chapter(8),chapter(9)];
  follow("first dots",n=>'Naruto.0'+pad(n)+'.1080p.AV1-Team.mkv',8,...local);
  follow("first dash",n=>'[Team] Naruto - '+pad(n)+' (1080p AV1).mkv',8,...local);
  follow("first plain",n=>'Naruto.S01E'+pad(n)+'.1080p.AV1-Team.mkv',8,...local);
  const current = season(7,1), right = 'Naruto.Shippuden.S07E02.1080p.BluRay.x265-Other.mkv';
  for (const n of [dash(144),dots(144).replace("WEB-DL.",""),season(1,144),e(144)]) {
    check("catalogue to "+n,current,[make(n)],n === season(1,144) ? undefined : n);
  }
  for (const n of [dash(143),dots(143).replace("WEB-DL.",""),season(1,143),alt(20)]) {
    check(n+" to catalogue",n,[make(right,other)],right);
  }
  for (const n of ["[Team] Naruto - 144 (1080p AV1).mkv","Boruto.Naruto.Next.Generations.S01E144.1080p.AV1-Team.mkv",
    "Naruto.Shippuden.The.Movie.2007.1080p.BluRay.AV1-Team.mkv"]) check("wrong show "+n,dash(143),[make(n)]);
  assert.equal(total,80);
  assert.deepEqual(failures,[]);
});

test("a running count cannot override catalogue evidence, title, delivery or another episode", () => {
  const item = (stem, tail = ".1080p.WEB-DL.AV1-Crew.mp4") => chapterFile(1,stem+tail);
  const file = n => item("Harbour.S01E"+n);
  const from = chapter(1,7), next = chapter(2,7), jump = chapter(3,7);
  const videos = [from,next,jump];
  noteEpisodeNumbers("tt7",videos,videos);
  const pick = (first,rows,settings = {}) => advanceChoice(first,rows,{from,next,...settings});
  assert.deepEqual(pick(file(143),[file(144)],{next:jump,action:"drawer"}),[]);
  assert.deepEqual(pick(file(143),[file(144)],{action:"retry",next:from}),[]);
  const local = item("Harbour.S07E01");
  assert.deepEqual(pick(local,[file(145),file(144)]),[]);
  assert.deepEqual(pick(local,[file(3)]),[]);
  assert.deepEqual(pick(local,[file(144)]),[], "an explicit season change needs corroboration");
  const seasons = [24,24,24,24,24,22].flatMap((size,i)=>Array.from({ length:size },(_,j)=>chapter(j+1,i+1)));
  const inventory = [...seasons,...videos];
  noteEpisodeNumbers("tt7",inventory,inventory);
  assert.deepEqual(pick(local,[file(144)]),[file(144)], "142 prior episodes prove the next ordinal");
  assert.deepEqual(pick(local,[file(145)]),[]);
  noteEpisodeNumbers("tt7",videos,videos);

  for (const [label,wrong] of [
    ["season",item("Harbour.S08E144")],["show",item("Other.S01E144")],
    ["film",item("Harbour.The.Movie.144")],["adjacent extra",item("Harbour.S01E144-E145")],
    ["path contradiction",{...file(144),url:file(145).url}],
    ["label contradiction",{...file(144),title:"Harbour.S01E145"}],
    ["other provider",{...file(144),url:file(144).url.replace("media.invalid","elsewhere.invalid")}],
    ["smaller",{...item("Harbour.S01E144",".720p.WEB-DL.AV1-Crew.mp4"),name:"[RD+] 720p"}],
    ["earlier file",{...file(144),url:file(143).url}], ["no cache",{...file(144),name:"1080p"}],
    ["hidden source",{...file(144),description:"Audio: French"}],
  ]) assert.deepEqual(pick(file(143),[wrong],{settings:{preferredAudioOnly:true}}),[],label);
  for (const [a,b] of [["2023","2024"],["143.6.GB","144.6.GB"],["143fps","144fps"],["143.bit","144.bit"],
    ["AV143","AV144"],["2023.06.12","2023.06.11"],["719","720"],["143p","144p"]]) {
    const form = n => item("Harbour."+n);
    assert.deepEqual(pick(form(a),[file(144)]),[],a);
    assert.deepEqual(pick(file(143),[form(b)]),[],b);
  }
  noteEpisodeNumbers("tt7",[{...from,absoluteNumber:143},{...next,absoluteNumber:151}],[from,next]);
  assert.deepEqual(pick(file(143),[file(144)]),[]);
});

const pictureFile = (n, range = "") => chapterFile(n,
  chapterName(n).replace("HEVC-Crew", "H265" + (range ? "." + range : "") + "-Crew"));

test("automatic Next keeps the watched SDR picture before a stronger HDR score", () => {
  const first = pictureFile(1, "SDR"), hdr = pictureFile(2, "HDR10"), sdr = pictureFile(2, "SDR");
  const selected = advanceChoice(first, [hdr, sdr]);
  assert.equal(selected.length, 2);
  assert.equal(selected[0], sdr);
});

test("automatic Next keeps the watched HDR10 picture before a DV sibling", () => {
  const first = pictureFile(1, "HDR10"), dv = pictureFile(2, "DV.HDR10"), hdr = pictureFile(2, "HDR10");
  assert.equal(pictureMode(dv), "dv");
  const selected = advanceChoice(first, [dv, hdr]);
  assert.equal(selected.length, 2);
  assert.equal(selected[0], hdr);
});

test("unknown picture metadata leaves a known mismatch in its existing slot", () => {
  const first = pictureFile(1, "SDR"), mismatch = pictureFile(2, "HDR10"),
    unknownFile = "Harbour.S01E02.1080p.WEB-DL-Crew.mkv",
    unknown = { ...pictureFile(2), url: "https://media.invalid/" + encodeURIComponent(unknownFile),
      behaviorHints: { ...pictureFile(2).behaviorHints, filename: unknownFile } };
  const selected = advanceChoice(first, [mismatch, unknown]);
  assert.equal(selected.length, 2);
  assert.equal(selected[0], mismatch);
  assert.equal(selected[1], unknown);
});

test("known DV HDR SDR siblings move only inside their occupied slots", () => {
  const first = pictureFile(1, "SDR"), dv = pictureFile(2, "DV.HDR10"),
    hdr = pictureFile(2, "HDR10"), sdr = pictureFile(2, "SDR"),
    unknownFile = "Harbour.S01E02.1080p.WEB-DL-Crew.mkv",
    unknown = { ...pictureFile(2), url: "https://media.invalid/" + encodeURIComponent(unknownFile),
      behaviorHints: { ...pictureFile(2).behaviorHints, filename: unknownFile } };
  const selected = advanceChoice(first, [dv, unknown, hdr, sdr]);
  assert.equal(selected.length, 4);
  assert.equal(selected[0], sdr);
  assert.equal(selected[1], dv);
  assert.equal(selected[2], unknown);
  assert.equal(selected[3], hdr);
});

test("picture continuity cannot cross a cached versus direct source tier", () => {
  const first = pictureFile(1, "SDR"), cachedMismatch = pictureFile(2, "HDR10"),
    directMatch = { ...pictureFile(2, "SDR"), name: "1080p" };
  const selected = advanceChoice(first, [cachedMismatch, directMatch]);
  assert.equal(selected.length, 2);
  assert.equal(selected[0], cachedMismatch);
});

test("picture continuity cannot jump to a different add-on installation", () => {
  const first = pictureFile(1, "SDR"), local = pictureFile(2, "HDR10"), foreign = pictureFile(2, "SDR");
  const source = {
    installedAt: (base) => base === "a", sameMedia: (candidate) => candidate === first,
    release: "edition", language: "en", tier: "cached", floor: 1080, height: 1080, picture: "sdr",
    member: (row) => ({ priority: 1, route: row.url, sameTeam: true, audio: "eligible" }),
  };
  const selected = episodeSiblings([
    { base: "a", addon: "Installed", streams: [local] },
    { base: "b", addon: "Other", streams: [foreign] },
  ], source, chapter(2), 0, [], EMPTY_RELEASES, "");
  assert.ok(source.member?.(local, chapter(2), undefined, "advance"));
  assert.deepEqual(selected, [local]);
});

test("heard language stays ahead of picture continuity", () => {
  const first = pictureFile(1, "SDR"), foreign = { ...pictureFile(2, "HDR10"), description: "Audio: French" },
    english = pictureFile(2, "SDR");
  const selected = advanceChoice(first, [foreign, english]);
  assert.equal(selected.length, 2);
  assert.equal(selected[0], english);
});

test("picture mode infers plain SDR only from a qualified filename", () => {
  assert.equal(pictureMode(pictureFile(1)), "sdr");
  assert.equal(pictureMode(pictureFile(1, "DV.HDR10")), "dv");
  assert.equal(pictureMode(pictureFile(1, "HLG")), "hlg");
  assert.equal(pictureMode(pictureFile(1, "NO.HLG")), "sdr");
  assert.equal(pictureMode(pictureFile(1, "HLGTest")), "sdr");
  assert.equal(pictureMode({ behaviorHints: { filename: "Bedroom.2160p.WEB-DL.H265-Crew.mkv" } }), "sdr");
  assert.equal(pictureMode({ name: "1080p", behaviorHints: { bingeGroup: "edition" } }), "unknown");
});

test("a terminal clip label survives release credit removal", () => {
  const first = chapterFile(1), full = chapterFile(2,chapterName(2).replace("Crew","Other"));
  for (const suffix of ["-sample","_sample","-trailer","-preview","-extras","-bonus"]) {
    for (const size of [undefined,60_000_000]) {
      const clip = chapterFile(2,chapterName(2).replace(".mkv",suffix + ".mkv"));
      clip.behaviorHints.videoSize = size;
      assert.deepEqual(advanceChoice(first,[clip]),[],suffix);
      assert.deepEqual(advanceChoice(first,[clip,full]),[full],suffix);
    }
  }
});

test("special folders need a full matching S00 coordinate on the file", () => {
  const special = (n,folder,filename = chapterName(n).replace("S01","S00")) =>
    ({ ...chapterFile(n,filename),description:folder + "/" + filename });
  const from = chapter(1,0), next = chapter(2,0);
  for (const folder of ["Harbour/Specials","Specials","OVA","Harbour/OVA"]) {
    const first = special(1,folder), right = special(2,folder);
    assert.deepEqual(advanceChoice(first,[right],{from,next}),[right],folder);
    assert.deepEqual(advanceChoice(chapterFile(1),[right],{next,action:"drawer"}),[right]);
    for (const file of [chapterName(2),"[Crew] Harbour - 02 (1080p).mkv",chapterName(3).replace("S01","S00")]) {
      assert.deepEqual(advanceChoice(first,[special(2,folder,file)],{from,next}),[],file);
    }
    assert.deepEqual(advanceChoice(chapterFile(1),[special(2,folder,chapterName(2))]),[]);
  }
});

test("a duplicate address or matching named hash is one file across installations", () => {
  for (const mirrored of [false,true]) for (const addon of [false,true]) {
    const first = namedRoute(1,"playback"), next = namedRoute(2);
    const copies = item => {
      const other = structuredClone(item);
      if (mirrored) {
        other.url = item.url.replace("origin","mirror");
        other.behaviorHints.videoHash = item.behaviorHints.videoHash = item === first ? "1234567890abcdef" : "fedcba0987654321";
      }
      return addon ? [fixtureGroup([item]),fixtureGroup([other],"b")] : [fixtureGroup([item,other])];
    };
    const previous = copies(first), original = copies(next);
    assert.equal(advanceChoice(first,original[0].streams,{previous,original})[0],next);
    for (const name of [namedRoute(3).behaviorHints.filename,next.behaviorHints.filename.replace("Crew","Rival")]) {
      const conflict = { ...next, behaviorHints:{ ...next.behaviorHints,filename:name } };
      assert.deepEqual(advanceChoice(first,[next],{original:[fixtureGroup([next]),fixtureGroup([conflict],"b")]}),[]);
    }
  }
});

test("a display abbreviation orders copies but cannot invent a country", () => {
  const first = chapterFile(1), clean = chapterFile(2);
  for (const tag of ["BD","CR","SD","MD","LA","IT","FR","DE","ES","JP","PT","AI","TO"]) {
    const item = {...chapterFile(2,chapterName(2),"mirror/" + chapterName(2)),description:"Harbour [" + tag + "] S01 1080p"};
    assert.deepEqual(advanceChoice(first,[item]),[item],tag);
    assert.equal(advanceChoice(first,[item,clean])[0],clean,tag);
  }
  for (const tag of ["US","UK","AU","NZ","CA"]) {
    assert.deepEqual(advanceChoice(first,[{...clean,description:"Harbour " + tag}]),[],tag);
  }
  assert.deepEqual(advanceChoice(first,[chapterFile(2,chapterName(2).replace("Harbour","Harbour.MD"))]),[]);
});

test("a catalogue premiere, its range and the air year of the requested season identify the edition", () => {
  const from = {...chapter(1),released:"2022-04-03"}, next = {...chapter(1,2),released:"2025-11-06"};
  const first = chapterFile(1), item = year => chapterFile(1,chapterName(1).replace("S01","S02").replace("Harbour.","Harbour." + year + "."));
  noteEpisodeNumbers("tt7",[from,next],[from,next],"2022–2025");
  for (const year of ["2021","2022","2023","2024","2025","2026","2020-2022","2024-2028"]) {
    const candidate = item(year);
    assert.deepEqual(advanceChoice(first,[candidate],{from,next}),[candidate],year);
  }
  for (const year of ["1999","2015-2018","2027"]) {
    assert.deepEqual(advanceChoice(first,[item(year)],{from,next}),[],year);
    const clean = chapterFile(1,chapterName(1).replace("S01","S02"));
    assert.deepEqual(advanceChoice(first,[{...clean,description:"Harbour (" + year + ")"}],{from,next}),[],year);
  }
});

test("a named delivery can change CDN or include a pack without hiding contradictory path selectors", () => {
  const file = (n,folder,host = "origin") => ({...chapterFile(n),url:"https://" + host + ".invalid/" + folder + "/" + chapterName(n)});
  const first = file(1,"dl/a1ZAbc");
  for (const folder of ["dl/b2ZDef","dld/Key02","a%2Fb%2Fc/play/k2","strem/tt7:1:2/rd/Key-2",
    "download/series/tt7:1:2/Key-2","api/v1/debrid/playback/user/-/code/" + encodeURIComponent("Harbour S01-S03 1080p WEB-DL")]) {
    const item = file(2,folder,"mirror");
    assert.deepEqual(advanceChoice(first,[item]),[item],folder);
    assert.equal(preloadEpisodeFile(item,[]),false,folder);
    assert.deepEqual(advanceChoice(first,[{...item,url:item.url.replace(chapterName(2),chapterName(3))}]),[]);
  }
  for (const prefix of ["dl/a3Key/1/3","strem/tt7:1:3/rd/k","download/series/tt9:1:2/Key-2",
    "files/tt7:1:3-mirror/other","files/pack-tt7:1:3/other","files/1/3/2/other",
    "dl/a3Key/S01E03","dl/a3Key/E03/next","dl/a3Key/2x08/next","dl/a3Key/" + chapterName(3),"dl/a3Key%2F1%2F3","delete","download/to/account"]) {
    assert.deepEqual(advanceChoice(first,[file(2,prefix)]),[],prefix);
  }
});

test("opaque provider slots never supply chapters, but readable names and full ids still do", () => {
  for (const middle of ["-e5-","_E05_","-ep3-","-3x88-","-S02E07-"]) {
    const code = "jYcfqFgarc89Lk5" + middle + "erT5Fpr7SbyR";
    for (const folder of ["api/v1/proxy/e." + code + ".zY79Lq","api/v1/debrid/playback/" + code + "/-/cfg"]) {
      const item = n => chapterFile(n,chapterName(n),folder + "/" + chapterName(n));
      const next = item(2);
      assert.deepEqual(advanceChoice(item(1),[next]),[next],middle);
      assert.deepEqual(advanceChoice(item(1),[item(3)]),[]);
    }
  }
});

test("P2P release credits and ready downloads do not override the actual transport or a pending badge", () => {
  for (const description of ["P2P","Group: P2P","Not P2P","Harbour S01 1080p WEB-DL-P2P","Download ready","Ready to download","Direct download"]) {
    const next = {...chapterFile(2),description};
    assert.deepEqual(advanceChoice(chapterFile(1),[next]),[next],description);
  }
  for (const extra of [{name:"[P2P] 1080p"},{name:"[RD U] 1080p"},{description:"Ready to download ⏳"},
    {description:"Not ready to download"},{description:"Download ready\n[RD download]"},
    {description:"Download ready\nUncached"},{description:"Direct download to service"},{description:"Downloading"},
    {sources:["dht:tracker"],infoHash:packHash}]) {
    assert.deepEqual(advanceChoice(chapterFile(1),[{...chapterFile(2),...extra}]),[]);
  }
});

test("per-upload groups may continue an independently named style only with matching service, picture and language", () => {
  for (const name of [n=>"Harbour.S01E0" + n + ".mkv",n=>"Harbour.S01E0" + n + ".1080p.WEB-DL.mkv",
    n=>"[Crew] Harbour - 0" + n + ".mkv", n=>"Harbour - 1x0" + n + " - " + (n===1?"One":"Two") + ".mkv"]) {
    const item = n => {
      const row = chapterFile(n,name(n),"dl/a" + n + "b/" + encodeURIComponent(name(n)));
      row.behaviorHints.bingeGroup = "comet|realdebrid|" + String(n).repeat(40);
      return row;
    };
    const first = item(1), next = item(2);
    assert.deepEqual(advanceChoice(first,[next]),[next],name(2));
    for (const bad of [{...next,name:"[TB+] 1080p"},{...next,name:"[RD+] 720p"},{...next,description:"Audio: French"},item(3)]) {
      assert.deepEqual(advanceChoice(first,[bad]),[],name(2));
    }
    assert.deepEqual(advanceChoice(first,[next],{settings:{hideWords:"harbour"}}),[]);
  }
});

test("a separate running count orders the listing, while another media filename remains a veto", () => {
  const from = chapter(1,2), next = chapter(2,2);
  const file = n => chapterFile(n,chapterName(n).replace("S01","S02"));
  for (const caption of ["E14","Episode 14","Harbour - 14","Harbour S01","Harbour Part 2"]) {
    const first = {...file(1),description:"E13"}, item = {...file(2),description:caption};
    assert.deepEqual(advanceChoice(first,[item],{from,next}),[item],caption);
    assert.deepEqual(advanceChoice(first,[{...item,description:"S02E03.mkv"}],{from,next}),[]);
    assert.deepEqual(advanceChoice(first,[{...item,description:caption + "\nAudio: French"}],
      {from,next,settings:{preferredAudioOnly:true}}),[]);
  }
});

test("an explicit episode leads a verified running count, never a guessed season-local number", () => {
  const videos = [1,2].flatMap(s=>Array.from({length:12},(_,i)=>chapter(i+1,s)));
  noteEpisodeNumbers("tt7",videos,videos);
  const from = videos[12], next = videos[13];
  const file = id => chapterFile(1,"[Crew] Harbour - " + id + " (1080p).mkv");
  const first = file("S02E01"), full = file("S02E02"), local = file("02"), running = file("14");
  assert.deepEqual(advanceChoice(first,[local],{from,next}),[]);
  assert.deepEqual(advanceChoice(first,[local,running],{from,next}),[running]);
  assert.deepEqual(advanceChoice(first,[running,local,full],{from,next}),[full,running]);
  assert.deepEqual(advanceChoice(file("13"),[local,full],{from,next}),[full]);
  assert.deepEqual(advanceChoice(file("01"),[local],{from,next}),[local]);
  assert.deepEqual(advanceChoice(first,[file("S2 - 02")],{from,next}).length,1);
});

test("a ready named HTTPS member retains its file identity without enabling a peer or preload", () => {
  const item = n => {
    const row = chapterFile(n,chapterName(n),"api/v1/debrid/playback/key/-/code/" + chapterName(n));
    row.name = "1080p";
    return {...row,infoHash:String(n).repeat(40),fileIdx:0};
  };
  const first = item(1), next = item(2);
  assert.deepEqual(advanceChoice(first,[next]),[next]);
  assert.equal(preloadEpisodeFile(next,[]),false);
  const bad = [{...next,name:"[P2P] 1080p"},{...next,sources:["dht:"+next.infoHash]},
    {...next,url:undefined},{...next,description:"Uncached"},{...next,fileIdx:-1},
    {...next,url:next.url.replace("E02","E03")},{...next,url:next.url.replace("https:","http:")}];
  for (const row of bad) assert.deepEqual(advanceChoice(first,[row]),[]);
});

test("opaque delivery exceptions do not apply to a standalone chapter or a readable folder", () => {
  const row = (n,code) => chapterFile(n,chapterName(n),"api/v1/debrid/playback/key/-/" + code + "/" + chapterName(n));
  const first = row(1,"code");
  for (const code of ["2x08","S02E07","Harbour-Lights-2x08-Release-Pack","OtherShow-S02E07-1080p-WEB-DL","E03",
    "HarbourLights2-2x08-OtherShow7","AnotherShow1-S02E07-NewRelease2"]) {
    assert.deepEqual(advanceChoice(first,[row(2,code)]),[],code);
  }
});

test("contradictory episode or service claims on another copy invalidate an address before filtering", () => {
  const first = namedRoute(1,"playback"), next = namedRoute(2);
  for (const extra of [{description:"S01E03.mkv"},{title:"Harbour S01E03"},{description:"Audio: French"}]) {
    const original = [fixtureGroup([next]),fixtureGroup([{...next,...extra}],"b")];
    assert.deepEqual(advanceChoice(first,[next],{original,settings:{preferredAudioOnly:true}}),[]);
  }
});

test("a TorBox pack folder preserves the selected name, index and named season", () => {
  const item = (n,folder = "Harbour S01",index = String(n)) => {
    const hint = cachedTorbox(n).behaviorHints.filename;
    const inner = encodeURIComponent(folder + "/" + hint);
    return {...cachedTorbox(n,{index,inner,group:"torrentio|" + packHash,digest:packHash}),name:"1080p"};
  };
  const first = item(1), next = item(2);
  assert.deepEqual(advanceChoice(first,[next]),[next]);
  for (const bad of [item(2,"Harbour S02"),item(2,"Harbour S01E03"),item(2,"Harbour S01","null"),
    {...next,url:next.url.replace("E02","E03")},{...next,url:next.url.replace("fixture","2x08")}]) {
    assert.deepEqual(advanceChoice(first,[bad]),[]);
  }
});

test("the selected coordinate stays authoritative over duplicate display names in a Comet address", () => {
  const item = n => chapterFile(n,chapterName(n),"config/playback/" + packHash + "/0/1/1/" + n +
    "/" + chapterName(n) + "?name=Harbour&torrent_name=" + chapterName(n));
  const first = item(1), next = item(2);
  assert.deepEqual(advanceChoice(first,[next]),[next]);
  for (const url of [next.url.replace("/1/2/","/1/3/"),next.url.replace("torrent_name=Harbour","torrent_name=Another"),
    next.url.replace("name=Harbour","name=Another"),next.url + "&torrent_name=" + chapterName(3)]) {
    assert.deepEqual(advanceChoice(first,[{...next,url}]),[]);
  }
});

test("an invalid absolute count cannot drop independent catalogue year evidence", () => {
  const from = {...chapter(1),absoluteNumber:1}, next = {...chapter(2),absoluteNumber:1};
  noteEpisodeNumbers("tt7",[from,next],[from,next],"2022");
  const first = chapterFile(1), right = chapterFile(2);
  const other = chapterFile(2,chapterName(2).replace("Harbour.","Harbour.1999."));
  assert.deepEqual(advanceChoice(first,[other],{from,next}),[]);
  assert.deepEqual(advanceChoice(first,[other,right],{from,next}),[right]);
});

function serviceRoute(n, route, service) {
  const file = chapterName(n);
  const [host,path] = {
    direct:["static.invalid","files/"],
    playback:["aggregate.invalid","api/v1/debrid/playback/key/-/code/"],
    worker:["worker.invalid","dl/a" + n + "b/"],
    unknown:["edge.invalid","dl/Blc" + n + "a/"],
    returnedAD:["ab1c.debrid.it","dl/cdA" + n + "abc/"],
    returnedPM:["cdn2.energycdn.com","dl/key" + n + "/999/0/code.01/"],
    returnedPMRoot:["premiumize.me","dl/key" + n + "/999/0/code.01/"],
    returnedNews:["members.easynews.com","dl/auto/auto/" + packHash + n + ".mkv/"],
    returnedRD:["fusion.invalid","streaming_provider/cfg/playback/realdebrid/" + packHash + "/1/" + n + "/"],
  }[route];
  const name = service === "none" ? "1080p" : service === "cached" ? "⚡ 1080p" : "[" + service.toUpperCase() + "+] 1080p";
  return { ...chapterFile(n),url:"https://" + host + "/" + path + file,name };
}

test("a badge can change on the same worker without granting access to another route", () => {
  for (const [before,after] of [["playback","worker"],["worker","playback"],["worker","unknown"],["worker","worker"]]) {
    for (const name of ["ad","rd","none","cached"]) {
      const first = serviceRoute(1,before,name), next = serviceRoute(2,after,name);
      assert.deepEqual(advanceChoice(first,[next]),[next],before + " to " + after + " " + name);
      for (const other of ["ad","rd","none","cached"].filter(value=>value!==name)) {
        const changed = serviceRoute(2,after,other);
        assert.deepEqual(advanceChoice(first,[changed]),before === after ? [changed] : [],name + " to " + other);
        assert.deepEqual(advanceChoice(first,[{...changed,description:"Uncached"}]),[]);
      }
    }
  }
});

test("a verified returned service takes precedence over a badge only on the same route", () => {
  for (const route of ["returnedAD","returnedRD"]) {
    const service = route==="returnedAD" ? "ad" : "rd", other = service==="ad" ? "rd" : "ad";
    for (const [before,after] of [["playback",route],[route,"playback"],[route,route]]) {
      for (const name of [service,"none"]) {
        const first = serviceRoute(1,before,name), next = serviceRoute(2,after,name);
        assert.deepEqual(advanceChoice(first,[next]),[next]);
        const mislabelled = serviceRoute(2,after,other);
        assert.deepEqual(advanceChoice(first,[mislabelled]),before === after ? [mislabelled] : []);
        const oneBadge = serviceRoute(2,after,name==="none"?service:"none");
        assert.deepEqual(advanceChoice(first,[oneBadge]),before === after ? [oneBadge] : []);
      }
      const mislabelled = serviceRoute(2,after,other);
      assert.deepEqual(advanceChoice(serviceRoute(1,before,other),[mislabelled]),before === after ? [mislabelled] : []);
    }
    for (const after of ["worker", "direct",route==="returnedAD"?"returnedRD":"returnedAD"]) {
      assert.deepEqual(advanceChoice(serviceRoute(1,route,"none"),[serviceRoute(2,after,"none")]),[]);
    }
  }
  const playback = serviceRoute(2,"playback","ad");
  assert.deepEqual(advanceChoice(serviceRoute(1,"playback","rd"),[playback]),[playback]);
  const plain = serviceRoute(1,"direct","rd"), original = serviceRoute(2,"direct","rd");
  const other = { ...serviceRoute(2,"direct","ad"), url:original.url.replace("/files/","/mirror/") };
  assert.deepEqual(advanceChoice(plain,[other,original]),[original,other]);
});

test("a verified unbadged TorBox resolver can follow the add-on, never a conflicting badge", () => {
  const item = n => ({...cachedTorbox(n,{group:"edition"}),name:"1080p"});
  const direct = item(1), right = item(2);
  const first = {...direct,url:"https://aggregate.invalid/api/v1/debrid/playback/key/-/code/" + direct.behaviorHints.filename};
  assert.deepEqual(advanceChoice(first,[right]),[right]);
  assert.deepEqual(advanceChoice({...first,name:"[RD+] 1080p"},[right]),[]);
  assert.deepEqual(advanceChoice(first,[{...right,name:"[RD+] 1080p"}]),[]);
  assert.deepEqual(advanceChoice(first,[{...right,name:"[TB+] 1080p"}]),[]);
});

for (const route of ["returnedAD","returnedPM","returnedPMRoot","returnedNews"]) {
  test("a refused provider for the watched team leaves other verified copies available (" + route + ")", () => {
    const first = serviceRoute(1,"playback","rd"), right = serviceRoute(2,"playback","rd");
    const conflict = serviceRoute(2,route,"rd");
    const rename = (item,word,replacement) => JSON.parse(JSON.stringify(item).replaceAll(word,replacement));
    const alternate = rename(right,"Crew","Other");
    for (const action of ["next","drawer"]) for (const preferredAudioOnly of [false,true]) {
      const select = rows => advanceChoice(first,rows,{action,settings:{preferredAudioOnly}});
      assert.deepEqual(select([alternate,conflict]),[alternate]);
      assert.deepEqual(select([conflict,alternate]),[alternate]);
      assert.deepEqual(select([conflict]),[]);
      assert.deepEqual(select([alternate]),[alternate]);
      assert.deepEqual(select([alternate,conflict,right]),[right,alternate]);
      for (const unrelated of [rename(conflict,"Crew","Third"),rename(conflict,"Harbour","Other"),
        rename(conflict,"E02","E03"),rename(conflict,"1080p","720p"),rename(conflict,"edition","another")]) {
        assert.deepEqual(select([alternate,unrelated]),[alternate]);
      }
    }
    assert.deepEqual(advanceChoice(first,[alternate,conflict],{settings:{hideWords:"crew"}}),[alternate]);
    const original = [fixtureGroup([alternate]),fixtureGroup([conflict],"another")];
    assert.deepEqual(advanceChoice(first,[alternate],{original}),[alternate]);
  });
}

test("episode copies agree on one file despite omitted hints or complementary language labels", () => {
  for (const route of ["direct","playback"]) {
    const first = serviceRoute(1,route,"rd"), own = serviceRoute(2,route,"rd");
    const other = JSON.parse(JSON.stringify(own).replaceAll("Crew","Other"));
    for (const description of ["English","MULTi","Dual Audio","🇬🇧 🇫🇷",undefined]) {
      const duplicate = row => ({...row,description,behaviorHints:{...row.behaviorHints,
        filename:description ? row.behaviorHints.filename.toLowerCase() : undefined}});
      for (const swapped of [false,true]) {
        const list = (row,extras = []) => {
          const groups = [fixtureGroup([...extras,row]),fixtureGroup([duplicate(row)],"another")];
          return swapped ? groups.reverse() : groups;
        };
        for (const action of ["next","drawer"]) {
          const result = advanceChoice(first,[other,own],{action,previous:list(first),original:list(own,[other]),
            settings:{preferredAudioOnly:true}});
          assert.deepEqual(result,[own,other],route + " " + description);
        }
      }
    }
    const absent = {...own,behaviorHints:{bingeGroup:"edition"}};
    for (const changed of ["Harbour","Crew","E02","1080p"]) {
      const wrong = {...own,behaviorHints:{...own.behaviorHints,
        filename:own.behaviorHints.filename.replace(changed,"Different")}};
      const original = [fixtureGroup([absent,own,wrong])];
      assert.deepEqual(advanceChoice(first,[own],{original}),[],changed);
    }
  }
});

test("episode copies combine audio before filtering and keep the same policy at playback", () => {
  const first = chapterFile(1), own = chapterFile(2), next = chapter(2);
  const other = chapterFile(2,chapterName(2).replace("Crew","Other"));
  const prior = [fixtureGroup([first])], seen = [own,other];
  const copy = description => ({...own,description});
  const select = (copies,strict) => {
    const source = episodeSource(prior,first,"en",chapter(1),next,{width:1920,height:1080,language:"en"},null,
      "next","Harbour","tt7",!strict);
    const original = [fixtureGroup(seen),fixtureGroup(copies,"b")];
    const chosen = episodeSiblings([group("a",...seen)],source,next,0,[],EMPTY_RELEASES,"",original);
    return [chosen,source.member(own,next,undefined,"advance")?.audio];
  };
  const foreign = copy("Audio: French");
  assert.deepEqual(select([foreign],true)[0],[other]);
  assert.deepEqual(select([foreign],false),[[other,own],"last"]);
  for (const mixed of [copy("Audio: English"),copy("Multi")]) {
    assert.deepEqual(select([foreign,mixed],true)[0],[own,other]);
    assert.deepEqual(select([mixed,foreign],false),[[own,other],"eligible"]);
  }
  for (const bad of [{description:"S01E03"},{description:"Trailer"}]) {
    assert.deepEqual(select([{...own,...bad}],false)[0],[other]);
  }
  // A malformed formatter line disqualifies its row. A separate clean row
  // on the same address still proves the identical named member.
  const bad = {...own,title:"Another.Show.S01E02.1080p.mkv"};
  assert.deepEqual(advanceChoice(first,[bad]),[]);
  assert.deepEqual(advanceChoice(first,[bad,own]),[own]);
});

test("a catalogue number belongs to its title before reading an additional edition year", () => {
  const from = chapter(1), next = chapter(2);
  for (const [title,stem,year] of [["Space: 1999","Space.1999","1975"],["Class of 2007","Class.of.2007","2023"],
    ["Ghost in the Shell: SAC_2045","Ghost.in.the.Shell.SAC_2045","2020"],["Blade Runner 2099","Blade.Runner.2099","2026"]]) {
    noteEpisodeNumbers("tt7",[from,next],[from,next],year);
    const item = (n,series = stem) => chapterFile(n,chapterName(n).replace("Harbour",series));
    const first = item(1), right = item(2), dated = item(2,stem + "." + year);
    const options = {from,next,title};
    assert.deepEqual(advanceChoice(first,[right],options),[right],title);
    assert.deepEqual(advanceChoice(first,[dated],options),[dated],title);
    assert.deepEqual(advanceChoice(first,[{...right,description:stem+" S01 1080p"}],options).length,1);
    for (const name of [stem+".1961",stem+".UK",stem.slice(0,-5),stem.slice(0,-4)+"2023"]) {
      assert.deepEqual(advanceChoice(first,[item(2,name)],options),[],name);
    }
    assert.deepEqual(advanceChoice(first,[{...right,title:stem+" (1961) S01"}],options),[]);
  }
});

test("a verified running number stays with its team across season changes", () => {
  const videos = [1,2,3].flatMap(s=>Array.from({length:12},(_,i)=>chapter(i+1,s)));
  noteEpisodeNumbers("tt7",videos,videos);
  const text = x => String(x).padStart(2,"0");
  const ordinal = n => chapterFile(n,"[Crew] Harbour - " + text(n) + " (1080p).mkv");
  for (const n of [12,13,24,26]) {
    const from = videos[n-1], next = videos[n];
    const explicit = team => chapterFile(2,"Harbour.S"+text(next.season)+"E"+text(next.episode)+".1080p.WEB-DL.HEVC-"+team+".mkv");
    const own = ordinal(n+1), other = explicit("Other"), local = explicit("Crew");
    for (const action of ["next","drawer"]) for (const preferredAudioOnly of [true,false]) {
      const pick = rows => advanceChoice(ordinal(n),rows,{from,next,action,settings:{preferredAudioOnly}});
      assert.equal(pick([other,own])[0],own);
      assert.equal(pick([own,other])[0],own);
      assert.equal(pick([own,other,local])[0],local);
      assert.deepEqual(pick([ordinal(n+2)]),[]);
    }
  }
});

test("a catalogue counting continuously across seasons proves the new running chapter", () => {
  const videos = Array.from({length:160},(_,i)=>chapter(i+1,i<65?1:i<130?2:3));
  noteEpisodeNumbers("tt7",videos,videos);
  const ordinal = n => chapterFile(n,"[Crew] Harbour - " + n + " (1080p).mkv");
  for (const n of [130,150]) {
    const from = videos[n-1], next = videos[n], action = n===130 ? "drawer" : "next";
    const first = chapterFile(n,"[Crew] Harbour - S0"+from.season+"E"+n+" (1080p).mkv");
    const right = ordinal(n+1);
    assert.deepEqual(advanceChoice(first,[ordinal(n+2),right],{from,next,action}),[right]);
  }
  const broken = videos.filter(row=>row.episode!==53);
  noteEpisodeNumbers("tt7",broken,broken);
  const first = chapterFile(150,"[Crew] Harbour - S03E150 (1080p).mkv");
  assert.deepEqual(advanceChoice(first,[ordinal(151)],{from:videos[149],next:videos[150]}),[]);
});

test("full named files distinguish ordinary folders, cached inner names and episode selectors", () => {
  for (const title of ["Upload","Transfer","Add Me"]) {
    const item = n => {
      const stem = title.replaceAll(" ",".") + ".";
      return JSON.parse(JSON.stringify(cachedTorbox(n)).replaceAll("Harbour%20",stem).replaceAll("Harbour ",stem));
    };
    const first = item(1), next = item(2);
    assert.deepEqual(advanceChoice(first,[next],{title}),[next],title);
    assert.deepEqual(advanceChoice(first,[{...next,url:next.url.replace("E02","E03")}],{title}),[]);
    const tv = (n,folder = "tv/"+encodeURIComponent(title)+"/Season%201") => {
      const file = chapterName(n).replace("Harbour",title.replaceAll(" ","."));
      return chapterFile(n,file,folder+"/"+file);
    };
    const expected = tv(2);
    assert.deepEqual(advanceChoice(tv(1),[expected],{title}),[expected]);
    for (const folder of ["tv/Upload/Season%202","tv/Transfer/Season%201","upload","transfer","tv/upload/account"]) {
      if (title === "Upload") assert.deepEqual(advanceChoice(tv(1),[tv(2,folder)],{title}),[],folder);
    }
  }
  const first = chapterFile(1);
  const item = (prefix,n=2) => chapterFile(n,chapterName(n),prefix+"/"+chapterName(n));
  for (const folder of ["2024/12/31","files/1/2/3/other","files/12/341","e3939895-1b2c-4d3e-a567-0e02b2c3d479",
    "playback/"+packHash+"/0/4","playback/"+packHash+"/1/2/14"]) {
    const row = item(folder);
    assert.deepEqual(advanceChoice(first,[row]),[row],folder);
  }
  for (const folder of ["1/3","files/2/1/3","delete","upload","transfer","account/1","Season.2","E03","S01E03",
    "playback/"+packHash+"/1/3","playback/"+packHash+"/0/1/3","cfg/playback/"+packHash+"/0/1/2/2"]) {
    assert.deepEqual(advanceChoice(first,[item(folder)]),[],folder);
  }
  const uuid = "e3939895-1b2c-4d3e-a567-0e02b2c3d479";
  const next = chapterFile(2);
  assert.deepEqual(advanceChoice(item(uuid,1),[next]),[next]);
});

test("episode badge changes stay on the verified team after exact-service copies and before other teams", () => {
  for (const route of ["worker","playback","direct"]) {
    const before = serviceRoute(1,route,"rd");
    const target = serviceRoute(2,route,"rd");
    const alt = JSON.parse(JSON.stringify(target).replaceAll("Crew","Other"));
    const exact = {...target,url:target.url.replace("a2b/","a2c/").replace("/code/","/code2/").replace("/files/","/files2/")};
    for (const service of ["none","tb"]) {
      const changed = {...serviceRoute(2,route,service),description:"Audio: English"};
      for (const action of ["next","drawer"]) for (const preferredAudioOnly of [true,false]) {
        const select = rows => advanceChoice(before,rows,{action,settings:{preferredAudioOnly}});
        assert.deepEqual(select([alt,changed]),[changed,alt],route);
        assert.deepEqual(select([alt,changed,exact]),[exact,changed,alt]);
        const foreign = {...changed,description:"Audio: French"};
        assert.deepEqual(select([foreign]),preferredAudioOnly?[]:[foreign]);
        assert.deepEqual(select([foreign,alt]),preferredAudioOnly?[alt]:[alt,foreign]);
        for (const bad of [{description:"Uncached"},{name:"[TB+] 1080p P2P"},{description:"Downloading"},{description:"Waiting"},
          {url:undefined,infoHash:"a".repeat(40),fileIdx:0},{url:changed.url.replace("E02","E03")}]) {
          assert.deepEqual(select([{...changed,...bad}]),[]);
        }
      }
    }
  }
});

test("paired TorBox links retain the verified inner member even if one badge is absent", () => {
  const item = n => cachedTorbox(n,{group:"edition"});
  const first = item(1), next = item(2);
  const blank = row => ({...row,name:"1080p"});
  assert.deepEqual(advanceChoice(blank(first),[next]),[next]);
  const missing = blank(next);
  assert.deepEqual(advanceChoice(first,[missing]),[missing]);
  const mislabelled = {...missing,name:"[RD+] 1080p"};
  assert.deepEqual(advanceChoice(first,[mislabelled]),[mislabelled]);
  assert.deepEqual(advanceChoice(first,[{...mislabelled,url:mislabelled.url.replace("E02","E03")}]),[]);
  assert.deepEqual(advanceChoice(first,[{...mislabelled,url:mislabelled.url.replace("fixture","other")}]),[]);
  assert.deepEqual(advanceChoice(first,[{...missing,url:missing.url.replace("E02","E03")}]),[]);
  assert.deepEqual(advanceChoice(first,[{...missing,url:missing.url.replace("fixture","other")}]),[]);
});

test("labelled handoffs keep a proven English team member when the cached badge changes", () => {
  for (const route of ["worker","playback","direct"]) {
    const entry = (n,service) => ({...serviceRoute(n,route,service),description:"Audio: English"});
    const first = entry(1,"rd"), next = chapter(2), groups = [fixtureGroup([first])];
    const source = reanchor(sourceAnchor(groups,first,"en",chapter(1),"Harbour"),1920,1080);
    const exact = entry(2,"rd");
    const rival = JSON.parse(JSON.stringify(exact).replaceAll("Crew","Other"));
    const pick = rows => bingePick([group("a",...rows)],source,0,[],EMPTY_RELEASES,"",next,[fixtureGroup(rows)]);
    for (const badge of ["tb","none"]) {
      const member = entry(2,badge);
      member.url = member.url.replace("/code/","/copy/").replace("/a2b/","/a2d/").replace("/files/","/mirror/");
      assert.equal(pick([rival,member]),member);
      assert.equal(pick([member,exact]),exact);
      for (const description of ["","French","Not cached","Pending"]) assert.equal(pick([{...member,description}]),undefined);
    }
  }
});

test("a badge change never grants an opaque service action or a different file renewal", () => {
  const first = serviceRoute(1,"direct","rd"), changed = serviceRoute(2,"direct","tb");
  for (const folder of ["resolve/other/config","redirect","requestdl","api/link","download"]) {
    const row = {...changed,url:changed.url.replace("/files/","/"+folder+"/")};
    assert.deepEqual(advanceChoice(first,[row]),[],folder);
  }
  const current = serviceRoute(1,"worker","rd"), from = chapter(1), next = chapter(2);
  const source = episodeSource([fixtureGroup([current])],current,"en",from,next,
    {width:1920,height:1080,language:"en"},null,"next","Harbour","tt7");
  const member = serviceRoute(2,"worker","tb");
  assert.ok(source.member(member,next,undefined,"advance"));
  assert.equal(source.member(member,next),undefined);
  assert.deepEqual(advanceChoice(current,[serviceRoute(1,"worker","tb")],{from,next:from,action:"retry"}),[]);
});

test("an explicit standalone audio line on a resolver preserves the same verified handoff", () => {
  const entry = n => ({...cachedTorbox(n,{group:"edition"}),description:"Audio: English"});
  const first = entry(1), next = {...entry(2),name:"1080p"};
  for (const action of ["next","drawer"]) assert.deepEqual(advanceChoice(first,[next],{action}),[next]);
});

test("the labelled-only fallback never gains permission for a peer or pending worker", () => {
  const first = {...serviceRoute(1,"worker","rd"),name:"[RD+] 1080p English"};
  const from = chapter(1), next = chapter(2), groups = [fixtureGroup([first])];
  const source = episodeSource(groups,first,"en",from,next,{width:1920,height:1080,language:"en"},null,
    "next","Harbour","tt7",false,true);
  for (const service of ["rd","tb","none"]) {
    const candidate = serviceRoute(2,"worker",service);
    candidate.name += " English";
    for (const description of ["P2P","Not cached","Pending","Downloading"]) {
      assert.equal(source.member({...candidate,description},next,undefined,"advance"),undefined,service+" "+description);
    }
  }
});

function resolverCopy(n, route, badge, team = "Crew") {
  const file = chapterName(n).replace("Crew",team);
  const directory = route === "store" ? "stremio/store/fixture/_/strem" :
    route === "key" ? "v0/store/link/fixture" :
    "resolve/" + route + "/fixture/" + String(n).repeat(40) + "/null/0";
  return {...chapterFile(n,file,directory+"/"+file), name:(badge ? "["+badge+"+] " : "")+"1080p English"};
}

function aggregatorCopy(n, resolver) {
  const hash = String(n).repeat(40);
  const file = chapterName(n);
  const routes = {
    torrentio:"resolve/realdebrid/fixture/"+hash+"/null/0",
    torz:"stremio/torz/fixture/_/strem/tt7:1:"+n+"/rd/"+hash+"/0",
    store:"stremio/store/fixture/_/strem", link:"v0/store/link/fixture",
    fusion:"streaming_provider/fixture/playback/realdebrid/"+hash+"/1/"+n,
    comet:"fixture/playback/"+hash+"/0/0/1/"+n,
  };
  return { ...chapterFile(n,file), name:"[RD+] 1080p English",
    url:"https://"+resolver+".invalid/"+routes[resolver]+"/"+file,
    behaviorHints:{ filename:file, bingeGroup:"edition", videoSize:711482194+n } };
}

test("a measured team follows a different resolver inside its original installation", () => {
  const routes = ["torrentio","torz","store","link","fusion","comet"];
  for (const before of routes) for (const after of routes) {
    if (before === after) continue;
    const first = aggregatorCopy(1,before), right = aggregatorCopy(2,after);
    const other = JSON.parse(JSON.stringify(aggregatorCopy(2,before)).replaceAll("Crew","Another"));
    assert.equal(advanceChoice(first,[other,right])[0],right,before+" to "+after);
    assert.deepEqual(advanceChoice(first,[{ ...right,url:right.url.replace("E02","E03") }]),[]);
    assert.deepEqual(advanceChoice(first,[right],{ original:[fixtureGroup([right],"foreign")] }),[]);
    assert.deepEqual(advanceChoice(first,[right],{ original:[{ ...fixtureGroup([right]), incompleteIdentity:true }] }),[]);
  }
});

test("a resolver switch checks the route, cache service, picture and member", () => {
  const start = aggregatorCopy(1,"comet");
  const torz = aggregatorCopy(2,"torz"), torrent = aggregatorCopy(2,"torrentio");
  const replace = (row,part,text) => ({ ...row,url:row.url.replace(part,text) });
  const replay = replace(torz,"2".repeat(40),"1".repeat(40));
  const first = aggregatorCopy(1,"torrentio");
  assert.deepEqual(advanceChoice(first,[replay]),[]);
  const different = replace(replay,"/0/Harbour","/1/Harbour");
  assert.deepEqual(advanceChoice(first,[different]),[different]);
  for (const row of [replace(torz,"/rd/","/tb/"),replace(torz,"tt7:1:2","tt7:1:3"),
    replace(torrent,"/realdebrid/","/unknown/"),replace(torrent,"/null/","/invalid/"),
    { ...torrent,name:"[AD+] 1080p" },{ ...torrent,description:"Uncached" },
    { ...torrent,behaviorHints:{ ...torrent.behaviorHints,proxyHeaders:{ request:{ Referer:"https://first.invalid/" } } } },
    JSON.parse(JSON.stringify(torz).replaceAll("WEB-DL.","")),JSON.parse(JSON.stringify(torz).replaceAll("1080p","720p"))])
    assert.deepEqual(advanceChoice(start,[row]),[],row.url);
});

test("only a confirmed second service may use another resolver key, including ungraded releases", () => {
  const first = resolverCopy(1,"realdebrid","RD");
  const other = resolverCopy(2,"alldebrid","AD");
  const key = row => ({ ...row,url:row.url.replace("/fixture/","/second/") });
  const ungraded = row => JSON.parse(JSON.stringify(row).replaceAll("WEB-DL.",""));
  const same = resolverCopy(2,"realdebrid","RD");
  const ready = key(other);
  assert.deepEqual(advanceChoice(first,[ready]),[ready]);
  assert.deepEqual(advanceChoice(first,[ready,same]),[same,ready]);
  assert.deepEqual(advanceChoice(first,[ready],{ original:[fixtureGroup([ready],"foreign")] }),[]);
  const plain = ungraded(ready);
  assert.deepEqual(advanceChoice(ungraded(first),[plain]),[plain]);
  for (const bad of [key(same),{ ...same,url:same.url.replace("2".repeat(40),"1".repeat(40)) },plain,
    { ...ready,name:"1080p English" },{ ...ready,name:"[RD+] 1080p English" },{ ...ready,description:"Not cached" }])
    assert.deepEqual(advanceChoice(first,[bad]),[],bad.name);
});

test("a number belongs to the complete catalogue title after the requested episode", () => {
  const from = chapter(3,2), next = { ...chapter(4,2),title:"24 Hours" };
  const member = (n,title) => chapterFile(n,"Harbour.S02E0"+n+" - "+title+".mkv");
  const first = member(3,"Previous");
  const pick = (row,video=next) => advanceChoice(first,[row],{ from,next:video });
  for (const title of ["24 Hours","24.Hours"]) {
    const right = member(4,title);
    assert.deepEqual(pick(right),[right]);
    assert.deepEqual(pick(right,chapter(4,2)),[]);
  }
  for (const bad of [member(5,"24 Hours"),member(4,"24 Hours - 05"),member(4,"24 Hours E05"),
    member(4,"24 Hours Later"),member(4,"24 Minutes")]) assert.deepEqual(pick(bad),[]);
  assert.deepEqual(pick(member(4,"05"),{ ...next,title:"05" }),[]);
});

test("a plain name moves between resolvers of one installation, without a team, a resolution or an SxxEyy mark", () => {
  const routes = {
    torrentio:(n,hash) => "resolve/realdebrid/fixture/"+hash+"/null/0",
    torz:(n,hash) => "stremio/torz/fixture/_/strem/tt7:1:"+n+"/rd/"+hash+"/0",
    store:n => "stremio/store/fixture/_/strem/st:store:rd:item"+n, link:() => "v0/store/link/fixture",
    fusion:(n,hash) => "streaming_provider/fixture/playback/realdebrid/"+hash+"/1/"+n,
    comet:(n,hash) => "fixture/playback/"+hash+"/0/0/1/"+n,
  };
  const row = (n,resolver,file) => ({ name:"[RD+] 1080p English",
    url:"https://"+resolver+".invalid/"+routes[resolver](n,String(n).repeat(40))+"/"+encodeURIComponent(file),
    behaviorHints:{ filename:file, bingeGroup:"edition", videoSize:711482194+n } });
  for (const name of [n => "Harbour - S01E0"+n+" - Chapter.mkv", n => "[Crew] Harbour S1 - 0"+n+" (1080p).mkv"])
    for (const before of Object.keys(routes)) for (const after of Object.keys(routes)) {
      if (before === after) continue;
      const first = row(1,before,name(1)), right = row(2,after,name(2)), message = before+" to "+after+" "+name(2);
      assert.deepEqual(advanceChoice(first,[right]),[right],message);
      assert.deepEqual(advanceChoice(first,[row(3,after,name(3)),right]),[right],message);
      for (const bad of [row(3,after,name(3)),row(2,after,name(2).replace("Harbour","Outsider")),
        { ...right,name:"[TB+] 1080p English" },{ ...right,behaviorHints:{ ...right.behaviorHints,bingeGroup:"other" } }])
        assert.deepEqual(advanceChoice(first,[bad]),[],message);
    }
});

test("a change of resolver still checks the service, file and query", () => {
  const first = aggregatorCopy(1,"torz");
  const replace = (row,part,text) => ({ ...row,url:row.url.replace(part,text) });
  const store = (n,id) => replace(aggregatorCopy(n,"store"),"/_/strem/","/_/strem/"+id+"/");
  const copy = store(2,"st:store:rd:item2");
  const torz = aggregatorCopy(2,"torz");
  const repair = aggregatorCopy(1,"store");
  const same = row => ({ ...row,url:row.url.replace(/^https:\/\/[^/]+/,"https://one.invalid") });
  const from = chapter(1);
  const retry = row => advanceChoice(same(repair),[same(row)],{ from,next:from,action:"retry" });
  assert.deepEqual(advanceChoice(first,[copy]),[copy]);
  const opaque = store(2,"release.A4bDE_c-9");
  const renewed = { ...opaque, url:opaque.url + "?token=synthetic" };
  assert.deepEqual(advanceChoice(first,[renewed]),[renewed]);
  assert.deepEqual(advanceChoice(store(1,"release.A4bDE_c-9"),[opaque]),[]);
  assert.deepEqual(advanceChoice(store(1,"st:store:rd:item1"),[copy]),[copy]);
  assert.deepEqual(retry(first),[same(first)]);
  for (const id of ["st:store:tb:item2","st:store:bogus:item2","st:store:rd:"]) {
    assert.deepEqual(advanceChoice(first,[store(2,id)]),[],id);
    assert.deepEqual(advanceChoice(store(1,id),[torz]),[],id);
  }
  assert.deepEqual(advanceChoice(store(1,"st:store:rd:item2"),[copy]),[]);
  for (const row of [torz,copy]) {
    const start = row === torz ? repair : first;
    assert.deepEqual(advanceChoice(start,[replace(row,".invalid/",".invalid:9443/")]),[]);
    for (const text of ["?redirect=true","?file_id=987","?idx=0","?service=torbox"])
      assert.deepEqual(advanceChoice(start,[{ ...row,url:row.url+text }]),[],text);
  }
  for (const row of [replace(first,"/rd/","/tb/"),replace(first,"/fixture/","/fixture/another/"),
    JSON.parse(JSON.stringify(first).replaceAll("WEB-DL.",""))])
    assert.deepEqual(retry(row),[],row.url);
  const original = same(repair);
  const labelled = sourceAnchor([fixtureGroup([original])],original,"en",chapter(1),"Harbour");
  assert.ok(labelled?.matchesDelivery);
  assert.equal(!!labelled.matchesDelivery(same(replace(torz,"/rd/","/tb/")),chapter(2)),false);
});

test("a dead link keeps its team when the same host offers it through another resolver", () => {
  const from = chapter(1), host = row => ({ ...row,url:row.url.replace(/^https:\/\/[^/]+/,"https://one.invalid") });
  const again = (n,resolver) => host(aggregatorCopy(n,resolver));
  const retry = (first,rows) => advanceChoice(first,rows,{ from,next:from,action:"retry" });
  for (const [before,after] of [["torz","store"],["store","torz"]]) {
    const first = again(1,before), copy = again(1,after);
    const other = JSON.parse(JSON.stringify(again(1,before)).replaceAll("Crew","Another"));
    assert.equal(retry(first,[other,copy])[0],copy,before+" to "+after);
    assert.deepEqual(retry(first,[again(2,after)]),[]);
  }
});

test("release words and a lone long number end a numbered title", () => {
  const from = chapter(3,2), member = (n,title) => chapterFile(n,"Harbour.S02E0"+n+" - "+title+".mkv");
  const pick = (title,tail=title) => { const row = member(4,tail);
    return advanceChoice(member(3,"Previous"),[row],{ from,next:{ ...chapter(4,2),title } }).length; };
  for (const tail of ["24 Hours WEBDL-1080p","24 Hours WEBRip-1080p","24 Hours HDTV-1080p","24 Hours Bluray-1080p","24 Hours DVD"])
    assert.equal(pick("24 Hours",tail),1,tail);
  for (const title of ["1984","911"]) assert.equal(pick(title),1,title);
  for (const [title,tail] of [["05","05"],["5","5"],["24 Hours","24 Hours - 05"],
    ["24 Hours","24 Hours.BD - 05"],["24 Hours","24 Hours DVD 05"],["24 Hours","24 Hours.Remux S02E05"],
    ["24 Hours","24 Hours Later"],["Dawn","1984"],["1984","1985"]])
    assert.equal(pick(title,tail),0,tail);
});

test("an established resolver keeps the verified team when its badge is missing or changes", () => {
  for (const route of ["realdebrid","store","key"]) for (const action of ["next","drawer"]) {
    const first = resolverCopy(1,route,"RD");
    const exact = resolverCopy(2,route,"RD"), blank = resolverCopy(2,route,"");
    const alternate = resolverCopy(2,route,"RD","Other");
    const changed = resolverCopy(2,route === "realdebrid" ? "alldebrid" : route,"AD");
    const earlier = {...exact,url:exact.url.replace("/22222222","/32222222")};
    const select = (before, rows, settings = {}) => advanceChoice(before,rows,{action,settings});
    assert.equal(select(resolverCopy(1,route,""),[exact])[0],exact,route);
    for (const row of [blank,changed]) {
      assert.equal(preloadEpisodeFile(row,[]),false);
      assert.equal(select(first,[alternate,row])[0],row,route);
      assert.equal(select(first,[row],{preferredAudioOnly:true})[0],row);
      if (route === "realdebrid") assert.equal(select(first,[row,earlier])[0],earlier);
      const french = {...row,name:row.name.replace("English","French")};
      assert.deepEqual(select(first,[french]),[french]);
      assert.deepEqual(select(first,[french,alternate]),[alternate,french]);
      assert.deepEqual(select(first,[french],{preferredAudioOnly:true}),[]);
    }
  }
});

test("a change of resolver service needs independent instant availability, even without badges", () => {
  for (const [before,after,code] of [["realdebrid","alldebrid","AD"],["alldebrid","realdebrid","RD"]]) {
    const first = resolverCopy(1,before,"");
    const foreign = resolverCopy(2,after,"");
    assert.deepEqual(advanceChoice(first,[foreign]),[]);
    const ready = resolverCopy(2,after,code);
    assert.deepEqual(advanceChoice(first,[ready]),[ready]);
    assert.deepEqual(advanceChoice(first,[{...foreign,name:"[HDR10+] 1080p English"}]),[]);
    const conflict = resolverCopy(2,after,code === "RD" ? "AD" : "RD");
    assert.deepEqual(advanceChoice({...first,name:conflict.name},[conflict]),[]);
    assert.deepEqual(advanceChoice({...first,name:ready.name},[ready]),[ready]);
  }
});

test("resolver badges never authorize a job, a peer, a different issuer or another member", () => {
  for (const route of ["realdebrid","store","key"]) {
    const first = resolverCopy(1,route,"RD"), row = resolverCopy(2,route,"");
    const replace = (old,value) => ({...row,url:row.url.replace(old,value)});
    for (const bad of [replace("fixture","other"),replace("fixture","fixture%2Fother"),replace("https:","http:"),
      replace("media.invalid","another.invalid"),replace("media.invalid","127.0.0.1"),replace("E02","E03"),
      replace("/fixture/","/upload/"),replace("media.invalid","user@media.invalid"),
      {...row,url:row.url+"?redirect=true"}, {...row,url:row.url+"?url=https://other.invalid"},
      {...row,behaviorHints:{...row.behaviorHints,bingeGroup:"other"}}, {...row,infoHash:packHash,fileIdx:2},
      ...["P2P","Uncached","Download","Direct Download","Waiting","Pending","Not ready"].map(description=>({...row,description}))]) {
      assert.deepEqual(advanceChoice(first,[bad]),[],bad.description || bad.url);
    }
    assert.deepEqual(advanceChoice(first,[row],{previous:[fixtureGroup([first],"b")]}),[]);
    if (route === "realdebrid") {
      assert.deepEqual(advanceChoice(first,[replace("2".repeat(40),"1".repeat(40))]),[]);
      assert.deepEqual(advanceChoice(first,[replace("realdebrid","custom")]),[]);
    }
  }
});

test("an action word in an exact release pack is part of the series, never a bare command", () => {
  for (const title of ["Upload","Transfer","Add Me","Delete Me","Remove","Account"]) {
    const series = title.replaceAll(" ","."), folder = series+".S01.1080p.WEB-DL.HEVC-Crew";
    const pack = (n,dir=folder,form="direct") => {
      const file = chapterName(n).replace("Harbour",series);
      const path = dir+"/"+file;
      const digest = String(n).repeat(40);
      const row = chapterFile(n,file,form === "direct" ? path :
        "resolve/torbox/fixture/"+digest+"/"+path+"/"+n+"/"+file);
      if (form !== "direct") row.name = "[TB+] 1080p";
      return row;
    };
    for (const form of ["direct","two names"]) {
      const first = pack(1,folder,form), right = pack(2,folder,form);
      for (const action of ["next","drawer"]) assert.deepEqual(advanceChoice(first,[right],{title,action}),[right],title+" "+form);
      for (const bad of [series,series+".Files","upload/"+folder,folder.replace("S01","S02"),folder.replace("S01","S01E03"),
          folder.replace("1080p","720p"),folder.replace("Crew","Other"),folder+"/account",folder+".download",folder+".mkv"]) {
        assert.deepEqual(advanceChoice(first,[pack(2,bad,form)],{title}),[],bad);
      }
    }
  }
});

test("the service stated by a resolver outranks another ready service even when its badge is absent", () => {
  for (const badge of ["RD",""]) {
    const first = resolverCopy(1,"realdebrid",badge);
    const same = resolverCopy(2,"realdebrid",badge ? "" : "RD"), changed = resolverCopy(2,"alldebrid","AD");
    assert.deepEqual(advanceChoice(first,[changed,same]),[same,changed]);
  }
});

test("anonymous or malformed resolver members cannot conceal a change of service", () => {
  const first = resolverCopy(1,"realdebrid",""), changed = resolverCopy(2,"alldebrid","");
  for (const row of [
    {...changed,behaviorHints:{bingeGroup:"edition"}},
    {...changed,url:changed.url+"?token=code"},
    {...changed,url:changed.url.replace("fixture","other")},
    {...changed,url:changed.url.replace("2".repeat(40),"invalid")},
    {...changed,url:changed.url.replace("media.invalid","media.invalid:9843")},
    {...changed,url:changed.url.replace("https:","http:")},
  ]) assert.deepEqual(advanceChoice(first,[row]),[],row.url);
  const plain = row => ({...row,behaviorHints:{...row.behaviorHints,bingeGroup:""}});
  assert.deepEqual(advanceChoice(plain(first),[plain(changed)]),[]);
});

test("an unready service change refuses only that row, even among order-reversed alternatives", () => {
  const first = resolverCopy(1,"realdebrid","RD");
  const conflict = resolverCopy(2,"alldebrid","RD");
  const other = resolverCopy(2,"realdebrid","RD","Other");
  const safe = resolverCopy(2,"realdebrid","");
  assert.deepEqual(advanceChoice(first,[conflict]),[]);
  assert.deepEqual(advanceChoice(first,[other,conflict]),[other]);
  assert.deepEqual(advanceChoice(first,[conflict,other]),[other]);
  assert.deepEqual(advanceChoice(first,[conflict,other,safe]),[safe,other]);
});

test("a matching resolver link outranks a different team despite a contradictory service label", () => {
  const correct = resolverCopy(1,"torbox","TB"), wrong = resolverCopy(2,"torbox","RD");
  const other = resolverCopy(2,"torbox","TB","Other");
  const ready = resolverCopy(2,"realdebrid","RD");
  for (const action of ["next","drawer"]) {
    for (const first of [correct,resolverCopy(1,"torbox",""),resolverCopy(1,"torbox","RD")]) {
      const select = (rows,settings={}) => advanceChoice(first,rows,{action,settings});
      assert.deepEqual(select([wrong]),[wrong]);
      assert.equal(select([other,ready,wrong])[0],wrong);
      assert.deepEqual(select([wrong],{preferredAudioOnly:true}),[wrong]);
      const french = {...wrong,name:wrong.name.replace("English","French")};
      assert.deepEqual(select([french]),[french]);
      assert.deepEqual(select([french,ready]),[ready,french]);
      assert.deepEqual(select([french],{preferredAudioOnly:true}),[]);
      for (const bad of [wrong.url.replace("fixture","other"),wrong.url.replace("fixture","upload"),
        wrong.url.replace("media.invalid","another.invalid"),wrong.url.replace("E02","E03"),
        wrong.url.replace("2".repeat(40),"1".repeat(40)),wrong.url.replace("2".repeat(40),"invalid"),
        wrong.url+"?redirect=true"]) assert.deepEqual(select([{...wrong,url:bad}]),[],bad);
    }
  }
  assert.equal(preloadEpisodeFile(wrong,[]),false);
});

test("a contradictory label cannot supply a new resolver's cache evidence", () => {
  const first = resolverCopy(1,"realdebrid","RD"), wrong = resolverCopy(2,"torbox","RD");
  const other = resolverCopy(2,"realdebrid","RD","Other");
  for (const description of ["[TB+]","[cached]","[instant]","(Instant TB)","⚡","TB ⚡","⚡ TorBox","⚡ HD"]) {
    const marked = {...wrong,description};
    assert.deepEqual(advanceChoice(first,[other,marked]),[marked,other],description);
  }
  for (const description of ["[RD+]","[AD+]","[RD⚡]","(Instant RD)","RD⚡","RD ⚡️","⚡ RD","⚡ Real-Debrid",
    "[HDR10+]","[cached]\nWaiting",
    "Uncached","P2P","Direct Download","Download","Queued"]) {
    assert.deepEqual(advanceChoice(first,[{...wrong,description},other]),[other],description);
  }
  const bare = resolverCopy(2,"torbox","");
  for (const name of ["[TB] [RD+] 1080p","(Instant RD) 1080p"]) {
    assert.deepEqual(advanceChoice(first,[{...bare,name}]),[],name);
  }
});

test("per-file groups compare the codec family, picture and cut on the measured Next handoff", () => {
  const upload = (n, tags, suffix = "mp4") => {
    const file = "Harbour.S01E0" + n + ".1080p.WEB-DL." + tags + "-Crew." + suffix;
    const row = chapterFile(n,file);
    row.behaviorHints.bingeGroup = "provider|" + String(n).repeat(40);
    return row;
  };
  for (const [before, after] of [["H.264","x264"],["H264","AVC"],["HEVC","x265"],["H.265","HEVC"],
    ["H.264","H.264.8bit"],["10bit.HEVC","HEVC"],["DV.HDR.HEVC","x265.HDR.DV"]]) {
    const first = upload(1,before), right = upload(2,after);
    assert.deepEqual(advanceChoice(first,[right]),[right],before + " to " + after);
  }
  const measured = upload(1,"H.264","mkv"), next = upload(2,"AVC");
  assert.deepEqual(advanceChoice(measured,[next]),[],"a new container is a separate upload");
  assert.deepEqual(advanceChoice(measured,[next],{settings:{hideWords:"AVC"}}),[]);
  for (const other of [upload(2,"AVC","mkv"),upload(2,"HEVC"),upload(2,"AV1"),upload(2,"AVC.DV"),
    upload(2,"AVC.Extended"),upload(2,"x264.Commentary"),upload(2,"AVC.Trailer"),upload(3,"AVC")]) {
    assert.deepEqual(advanceChoice(upload(1,"H.264"),[other]),[],other.behaviorHints.filename);
  }
  assert.deepEqual(advanceChoice(upload(1,"8bit.HEVC"),[upload(2,"10bit.x265")]),[]);
});

test("short provider IDs and exact file groups still need the same installation, team, source and numbered file", () => {
  for (const tag of [(n)=>"provider|x9GfR17" + n, (n)=>"provider|" + (41978+n), (n)=>"provider|" + n,
    (n)=>"provider|1fb0050e-b402-4920-ab38-205c2002ae6" + n, (n)=>"prov-" + String(n).repeat(40), (_,file)=>file]) {
    const upload = (n, file = chapterName(n)) => {
      const row = chapterFile(n,file);
      row.behaviorHints.bingeGroup = tag(n,file);
      return row;
    };
    const first = upload(1), right = upload(2);
    assert.deepEqual(advanceChoice(first,[right]),[right]);
    assert.deepEqual(advanceChoice(first,[right],{previous:[fixtureGroup([first],"other")]}),[]);
    assert.deepEqual(advanceChoice(first,[right],{settings:{hideWords:"Crew"}}),[]);
    for (const bad of [upload(3), {...right,name:"[TB+] 1080p"}, {...right,description:"Audio: French"},
      ...["Other.S01E02.1080p.WEB-DL.HEVC-Crew.mkv","Harbour.2024.S01E02.1080p.WEB-DL.HEVC-Crew.mkv",
        ...[["Crew","Other"],["-Crew",""],["1080p","720p"],["WEB-DL","WEBRip"],["HEVC","AV1"],
          ["HEVC","HEVC.SAMPLE"]].map(change => chapterName(2).replace(...change))].map(file => upload(2,file))]) {
      assert.deepEqual(advanceChoice(first,[bad],{settings:{preferredAudioOnly:true}}),[],bad.behaviorHints.filename);
    }
  }
});

test("generic episode addresses retain the complete file, coordinate, extension and explicit filters", () => {
  const row = (n, leaf, file = chapterName(n).replace("HEVC-Crew.mkv","H.264-Crew.mp4")) =>
    chapterFile(n,file,leaf.replace("N",String(n)));
  for (const leaf of ["stream-S01E0N","video.S01E0N.mp4","watch-S01E0N","file-S01E0N",
    "movie.S01E0N.mp4","play-S01E0N","media-S01E0N","episode-S01E0N"]) {
    const first = row(1,leaf), right = row(2,leaf);
    assert.deepEqual(advanceChoice(first,[right]),[right],leaf);
    assert.deepEqual(advanceChoice(first,[right],{settings:{hideWords:"Crew"}}),[]);
    for (const bad of ["stream-S01E03","video.S02E02.mp4","watch-S01E02-E03","Other-S01E02","video.S01E02.mkv",
      "Harbour.US.S01E02.mp4","stream-S01E02-Trailer","Season%202/stream-S01E02","watch-S01E02?id=S01E03"]) {
      assert.deepEqual(advanceChoice(first,[row(2,bad)]),[],bad);
    }
    assert.deepEqual(advanceChoice(first,[row(3,"stream-S01E02")]),[]);
    assert.deepEqual(advanceChoice(first,[{...right,description:"Audio: French"}],{settings:{preferredAudioOnly:true}}),[]);
  }
});

for (const shape of ["32 hex", "short", "bare", "filename", "different badge"]) {
  test("a second Next carries only the admitted rotating upload before its first picture (" + shape + ")", () => {
    const file = n => {
      const label = shape === "different badge" && n === 2 ? "HEVC.Atmos" : "HEVC";
      const name = chapterName(n).replace("HEVC",label);
      const row = chapterFile(n,name);
      const width = shape === "short" ? 4 : shape === "32 hex" ? 32 : 40;
      const id = shape === "filename" ? name : String(n).repeat(width);
      row.behaviorHints.bingeGroup = shape === "bare" ? id : "provider|" + id;
      return row;
    };
    const [one,two,three,four] = [1,2,3,4].map(file);
    const [from,here,next,later] = [1,2,3,4].map(n=>chapter(n));
    const measured = episodeSource([fixtureGroup([one])],one,"en",from,here,
      {width:1920,height:1080,language:"en"}, null,"next","Harbour");
    assert.ok(measured?.member(two,here,undefined,"advance"));
    const carry = (row = two, destination = next, action = "next", group = fixtureGroup([row])) =>
      episodeSource([group],row,"en",here,destination,null,measured,action,"Harbour");
    const source = carry();
    assert.ok(source?.member(three,next,undefined,"advance"));
    assert.equal(source.floor,measured.floor);
    assert.ok(carry(two,later,"drawer")?.member(four,later,undefined,"advance"));
    assert.equal(carry(two,next,"next",fixtureGroup([two],"other")),null);
    assert.equal(carry(three),null);
    const conflict = {...two,behaviorHints:{...two.behaviorHints,filename:chapterName(4)}};
    assert.equal(carry(two,next,"next",fixtureGroup([two,conflict])),null);
    assert.equal(carry(two,here,"retry"),null);
    assert.equal(source.member(four,next,undefined,"advance"),undefined);
    assert.equal(source.member({...three,name:"[TB+] 1080p"},next,undefined,"advance"),undefined);
  });
}

test("a transliterated catalogue title retains the measured upload without losing its series check", () => {
  const first = chapterFile(1), next = chapterFile(2,chapterName(2).replace("HEVC","HEVC.Atmos"));
  first.behaviorHints.bingeGroup = "provider|" + "a".repeat(32);
  next.behaviorHints.bingeGroup = "provider|" + "b".repeat(32);
  assert.deepEqual(advanceChoice(first,[next],{title:"Harbøur"}),[next]);
  assert.deepEqual(advanceChoice(first,[next],{title:"Harbøur County"}),[]);
});
