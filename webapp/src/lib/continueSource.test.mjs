import { test } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

registerHooks({ resolve(name, context, next) {
  if (name === "./store" && context.parentURL?.endsWith("/continueSource.ts")) {
    return { url: "data:text/javascript,export const cwSource = () => undefined;", shortCircuit: true };
  }
  if (name.startsWith(".") && !/\.[a-z]+$/i.test(name) && context.parentURL) {
    const url = new URL(name + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(name, context);
} });
const { directFileRecovery, directRelease, listedResumeFiles, playedFile, sameCopy } = await import("./continueSource.ts");
const { resumeAudio } = await import("./streamRanking.ts");
test("resume reads the complete spoken list and leaves subtitles, titles and group names out", () => {
  function check(description, wanted, bingeGroup) {
    const row = { description, behaviorHints: { bingeGroup } };
    assert.deepEqual([...resumeAudio(row)].sort(), wanted, description || bingeGroup);
  }
  for (const sign of ["", "🌐 ", "🗣️ ", "🔊 ", "🎧 "]) {
    for (const separator of [" | ", " · ", " • ", ", ", " / ", " ⸱ "]) {
      const label = sign + "English" + separator + "Italian";
      check(label + "\nSubs: French • Spanish", ["en", "it"]);
      check(sign + "🇬🇧" + separator + "Italian", ["en", "it"]);
      check(sign + "English" + separator + "🇮🇹", ["en", "it"]);
    }
  }
  check("🗣️ ENG ⸱ ITA ∙ SPA", ["en", "es", "it"]);
  check("🎧 Italian | 💬 English", ["it"]);
  check("Audio: French\nSubs: 🇬🇧 • Italian", ["fr"]);
  check("Subs: English | Italian", []);
  check("💬 English | Italian", []);
  check("An English Summer\nIn the library", []);
  check("🇬🇧 English subtitles", []);
  check("It", []);
  check("", ["en", "it"], "source|720p|English / Italian");
  check("", [], "English|720p|WEB-DL");
});
const base = "https://addon.invalid/manifest.json";
const episode = { id: "show:1:2", season: 1, episode: 2 };
const file = (signature, name = "[RD+]") => ({
  name, url: "https://media.invalid/show.S01E02.mp4?sig=" + signature,
  behaviorHints: { filename: "show.S01E02.mp4", videoSize: 876543210, bingeGroup: "same-pack" },
});
function listing(selected, ...replies) {
  let valid = true, reads = 0;
  const accepted = [];
  const recovery = directFileRecovery({
    selected, episode, groups: [{ transportUrl: base, streams: [selected] }],
    current: () => valid, allowed: () => true,
    refresh: async () => [{ transportUrl: base, streams: replies[reads++] ?? [] }],
    accept: (row, url) => accepted.push([row, url]),
  });
  return { recovery, accepted, reads: () => reads, retire: () => { valid = false; },
    next: (floor = 2160) => recovery.next(floor, new AbortController().signal, () => true) };
}

test("a pack heading may describe one verified episode without authorising other members", () => {
  const selected = file("signed","[RD+] 1080p");
  const group = [{transportUrl:base,streams:[selected]}];
  for (const heading of ["Season 1 pack","Season 1-2 Complete","Season pack","S01-S03 + Extras"]) {
    selected.title = heading;
    assert.ok(playedFile(group,selected,episode),heading);
  }
  for (const heading of ["Season 2 pack","Season 2-3 Complete","Season 1 S01E02-E04","Disc 2","3 of 5",
      "Complete • bonus feature","Season pack S01E05"]) {
    selected.title = heading;
    assert.equal(playedFile(group,selected,episode),undefined,heading);
  }
  selected.title = "Season 1 pack";
  assert.equal(playedFile(group,selected,null),undefined);
  selected.url = selected.url.replace(".invalid/",".invalid/Disc-1/");
  selected.title = "Volume 1";
  assert.equal(playedFile(group,selected,episode),undefined);
});

test("a resolver may renew only a proven member of its own service, never replay from CW", async () => {
  const member = (service = "torbox", key = "a") => {
    const row = file("one","2160p");
    const name = row.behaviorHints.filename = "Show.S01E02.2160p.WEB-DL.HEVC-Group.mp4";
    row.url = "https://media.invalid/resolve/" + service + "/cfg/" + key.repeat(40) + "/null/0/" + name;
    return row;
  };
  const initial = member(), rotated = member("torbox","b");
  const fresh = {...initial,url:initial.url + "?sig=renewed"};
  assert.equal(playedFile([{transportUrl:base,streams:[initial]}], initial, episode),undefined);
  assert.equal(await listing(initial,[fresh]).next(),fresh.url);
  const key = row => directRelease(row,episode,"Show")?.key;
  assert.ok(key(initial));
  for (const invalid of [member("other","b"),member("torbox/resolve/other","b"),
      {...fresh,url:fresh.url.replace("/cfg/","/")},{...fresh,url:fresh.url.replace(".mp4",".mkv")},
      {...fresh,url:fresh.url.replace("S01E02","S01E03")}, {...fresh,url:fresh.url.replace("/null/0/","/null/1/")},
      {...fresh,url:fresh.url.replace("/cfg/","/other/")}, {...fresh,url:fresh.url.replace("/null/0/","/1/0/")}, rotated]) {
    assert.equal(await listing(initial,[invalid]).next(),null);
    assert.notEqual(key(invalid),key(initial));
  }
  // A changed pack needs independent proof of the same media file.
  initial.behaviorHints.videoHash = rotated.behaviorHints.videoHash = "ab".repeat(8);
  assert.equal(await listing(initial,[rotated]).next(),rotated.url);
  for (const invalid of [{...rotated,url:rotated.url.replace("/null/0/","/null/1/")},
      {...rotated,url:rotated.url.replace("/cfg/","/other/")},
      {...rotated,behaviorHints:{...rotated.behaviorHints,videoHash:"cd".repeat(8)}},
      {...rotated,behaviorHints:{...rotated.behaviorHints,videoSize:111111111}}]) {
    assert.equal(await listing(initial,[invalid]).next(),null);
  }
});

test("an active proxy or MKV renewal never relaxes the Continue Watching key", async () => {
  for (const route of ["api/v1/proxy/e.auth.old/","original/"]) {
    const selected = file("old", "2160p");
    selected.behaviorHints.filename = "show.S01E02.2160p.HEVC-Group.mkv";
    selected.url = "https://media.invalid/" + route + selected.behaviorHints.filename;
    const next = {...selected,url:selected.url.replace("old","new").replace("original","changed")};
    const groups = [{transportUrl:base,streams:[selected]}];
    assert.equal(playedFile(groups, selected, episode), undefined);
    const f = listing(selected,[next]);
    assert.ok(f.recovery);
    assert.equal(await f.next(),next.url);
    assert.equal(playedFile([{transportUrl:base,streams:[next]}],next,episode),undefined);
  }
});
test("a movie can renew its mounted address again after verified progress", async () => {
  const make = key => ({name:"2160p",url:"https://media.invalid/movie.mp4?sig=" + key,
    behaviorHints:{filename:"movie.mp4",videoSize:876543210}});
  const selected=make("initial"), replies=[make("one"),make("two")];
  const repair=directFileRecovery({selected,episode:null,groups:[{transportUrl:base,streams:[selected]}],
    current:()=>true,allowed:()=>true,accept:()=>{},refresh:async()=>[{transportUrl:base,streams:[replies.shift()]}]});
  const signal=new AbortController().signal;
  const first=await repair.next(2160,signal,()=>true);
  assert.equal(first,make("one").url);
  assert.equal(await repair.next(2160,signal,()=>true),null);
  repair.rearm(first);
  assert.equal(await repair.next(2160,signal,()=>true),make("two").url);
});

test("after a long outage only the confirmed mounted file can enter later retries", async () => {
  const selected = file("first","2160p");
  const repair = directFileRecovery({
    selected, episode, groups:[{transportUrl:base,streams:[selected]}],
    current:()=>true, allowed:()=>true, accept:()=>{},
    refresh:async()=>[{transportUrl:base,streams:[],issue:"HTTP 503"}],
  });
  assert.equal(await repair.next(2160,new AbortController().signal,()=>true), null);
  assert.equal(repair.reopen(selected.url),true);
  assert.equal(repair.opening(selected.url),true);
  assert.equal(repair.opening(selected.url + "other"),false);
  assert.equal(repair.reopen(selected.url),false);
});

test("an opaque running address can reopen only itself, never a new link or an opening", async () => {
  const code = "e5" + "a".repeat(30);
  for (const tail of [code, "6f1b2c3d-e509-4a6b-8c7d-9e0f1a2b3c4d", "cd400424-a2d0-4994-890a-7972921de279",
    "show.S01E02.mp4?sig=key&dl=1", "show.S01E02.mp4?sig=key&download=1",
    "show.S01E02.mp4?n=CREWE02", "show.S01E02.mp4?api_password=demo"]) {
    const selected = { ...file("old", "2160p"), url:"https://media.invalid/" + tail };
    const fresh = file("new", "2160p");
    const job = listing(selected, [fresh, structuredClone(selected)]);
    assert.ok(job.recovery, tail);
    assert.equal(job.recovery.opening(selected.url), false);
    assert.equal(job.recovery.rememberable, false);
    assert.equal(await job.next(), null);
    assert.equal(job.recovery.reopen(fresh.url), false);
    assert.equal(job.recovery.reopen(selected.url), true);
    assert.equal(job.recovery.reopen(selected.url), false);
    assert.deepEqual(job.accepted, []);
    const moved = listing(selected, [fresh]);
    assert.equal(await moved.next(), null);
    assert.equal(moved.recovery.reopen(selected.url), false);
    const other = structuredClone(selected);
    other.title = "Show S01E03";
    const conflict = listing(selected, [selected, other]);
    assert.equal(await conflict.next(), null);
    assert.equal(conflict.recovery.reopen(selected.url), false);
  }
});

test("a reordered download address at another installation blocks the running file retry", async () => {
  const selected = file("old","2160p");
  selected.url += "&dl=1";
  const alias = {...selected,url:selected.url.replace("sig=old&dl=1","dl=1&sig=old")};
  const groups = [{transportUrl:base,streams:[selected]},{transportUrl:"other",streams:[alias]}];
  const repair = directFileRecovery({selected,episode,groups,current:()=>true,allowed:()=>true,
    accept:()=>assert.fail("no replacement"),refresh:async()=>assert.fail("ambiguous installation")});
  assert.equal(await repair.next(2160,new AbortController().signal,()=>true),null);
  assert.equal(repair.reopen(selected.url),false);
});

test("a running address still refuses contradictory labels, selectors and expired signatures", () => {
  const code = "e5" + "a".repeat(30);
  for (const tail of ["S01E03/" + code, "E03/" + code, "show.S01E03.mp4?dl=1", code + "?s=1&e=3&dl=1",
    code + "?n=CREWE03", code + "?n=3", code + "?n=sample", code + "?n=a&n=b",
    code + "?n=other", code + "?n=crewE03-clip", code + "?n=video1978", code + "?n=E03E02", code + "?n=Part1",
    code + "?file=1&dl=1", code + "?path=S01E03.mp4&dl=1", code + "?dl=1&dl=1", code + "?dl=1&expires=1000000000",
    code + "?dl=1&sig=one&sig=two", "redirect/" + code, "show-E03-" + code]) {
    const selected = { ...file("old", "2160p"), url:"https://media.invalid/" + tail };
    assert.equal(listing(selected).recovery, undefined, tail);
  }
});

test("an unlabelled measured episode can renew its exact signed file, never a conflicting or lower one", async () => {
  const first = file("old"), next = file("fresh");
  const f = listing(first, [first, next]);
  assert.ok(f.recovery);
  assert.equal(await f.next(), next.url);
  assert.deepEqual(f.accepted, [[next, next.url]]);
  assert.ok(f.recovery.confirmed(next));
  const otherFile = file("new");
  otherFile.behaviorHints.videoSize++;
  for (const mismatch of [file("new", "720p"), otherFile]) {
    const changed = listing(first, [mismatch]);
    assert.equal(await changed.next(), null);
    assert.deepEqual(changed.accepted, []);
  }
  const lower = listing(file("old", "720p"), [file("new", "720p")]);
  assert.equal(await lower.next(), null);
  assert.equal(lower.reads(), 0);
  const unknown = listing(first, [next]);
  assert.equal(await unknown.next(0), null);
  assert.equal(unknown.reads(), 0);
});

test("a final opening spends the running renewal and retires the earlier signature", async () => {
  const first = file("first","2160p"), next = file("second","2160p");
  let reads = 0;
  const repair = directFileRecovery({
    selected:first, episode, refreshOpening:true, groups:[{transportUrl:base,streams:[first]}],
    current:()=>true, allowed:()=>true, accept:()=>{},
    refresh:async () => { reads++; return [{transportUrl:base,streams:[first,next]}]; },
  });
  const signal = new AbortController().signal;
  assert.equal(await repair.refreshOpening(first.url,2160,signal,()=>true),next.url);
  assert.equal(repair.opening(first.url),false);
  assert.equal(repair.opening(next.url),true);
  assert.equal(await repair.refreshOpening(next.url,2160,signal,()=>true),null);
  repair.rearm(first.url);
  assert.equal(await repair.next(2160,signal,()=>true),null);
  assert.equal(reads,1);
  repair.rearm(next.url);
  assert.equal(await repair.next(2160,signal,()=>true),null,"used signatures stay spent");
  assert.equal(reads,2);
});

test("renewal requires a fresh playback confirmation from the current file before another listing", async () => {
  const first = file("first", "2160p"), next = file("second", "2160p"), third = file("third", "2160p");
  const f = listing(first, [first, next], [first, next, third], [first, next]);
  assert.equal(await f.next(), next.url);
  assert.equal(await f.next(), null);
  f.recovery.rearm(first.url);
  assert.equal(await f.next(), null);
  assert.equal(f.reads(), 1);
  f.recovery.rearm(next.url);
  assert.equal(await f.next(), third.url);
  assert.equal(f.recovery.confirmed(next), undefined);
  assert.ok(f.recovery.confirmed(third));
  f.recovery.rearm(third.url);
  assert.equal(await f.next(), null, "a previous signature is never a new link");
  assert.equal(f.reads(), 3);
  f.retire();
  f.recovery.rearm(third.url);
  assert.equal(await f.next(), null);
  assert.equal(f.reads(), 3);
});

test("expiry follows the current signed address after a renewal", async t => {
  const now = Date.now();
  t.mock.timers.enable({ apis: ["Date"], now });
  const first = file("first", "2160p"), next = file("second", "2160p");
  first.url += "&expires=" + (now + 60_000);
  next.url += "&expires=" + (now + 180_000);
  const f = listing(first, [first, next]);
  t.mock.timers.tick(75_000);
  assert.equal(f.recovery.expired(), true);
  assert.equal(await f.next(), next.url);
  assert.equal(f.recovery.expired(), false);
  t.mock.timers.tick(120_000);
  assert.equal(f.recovery.expired(), true);
});

test("a reply overtaken by a seek keeps the previous file and the one-attempt limit", async () => {
  const first = file("first", "2160p"), playing = file("second", "2160p");
  const discarded = file("unused", "2160p"), last = file("last", "2160p");
  const f = listing(first, [playing], [discarded], [discarded, last]);
  assert.equal(await f.next(), playing.url);
  f.recovery.rearm(playing.url);
  assert.equal(await f.next(), discarded.url);
  f.recovery.discard(playing.url);
  assert.ok(f.recovery.confirmed(discarded), "only the unused reply itself may be discarded");
  f.recovery.discard(discarded.url);
  assert.ok(f.recovery.confirmed(playing));
  assert.equal(f.recovery.confirmed(discarded), undefined);
  f.recovery.rearm(discarded.url);
  assert.equal(await f.next(), null, "discarding a reply grants no immediate retry");
  f.recovery.rearm(playing.url);
  assert.equal(await f.next(), last.url);
  assert.equal(f.reads(), 3);
});

for (const shape of ["duplicate address","duplicate key","different address","different file","incomplete","other provider"]) {
  test("ambiguous original file never authorises a new link (" + shape + ")", async () => {
    const selected = file("old"), copy = file(shape === "duplicate key" ? "other" : "old");
    if (shape === "different file") copy.behaviorHints.videoSize++;
    const groups = [{transportUrl:base,streams:[selected,copy],incompleteIdentity:shape === "incomplete"}];
    if (shape === "other provider") groups.push({transportUrl:"other",streams:[copy]});
    const reply = shape === "different address" ? [file("new")] : [selected,file("new")];
    const recovery = directFileRecovery({selected,episode,groups,current:() => true,allowed:() => true,
      refresh:async () => [{transportUrl:base,streams:reply}],accept:() => assert.fail("no renewal")});
    assert.equal(await recovery.next(2160,new AbortController().signal,() => true),null);
    assert.equal(recovery.reopen(selected.url),shape === "duplicate address" || shape === "duplicate key" || shape === "different address");
    assert.equal(recovery.reopen(selected.url),false);
    assert.equal(playedFile(groups,selected,episode),undefined);
  });
}

for (const shape of ["duplicate", "same address", "missing bytes", "reported bytes", "one byte", "own upload",
    "wrong bytes", "wrong member", "wrong service", "wrong origin", "inconsistent", "expired"]) {
  test("a retained file is retried in place without accepting a new address (" + shape + ")", async () => {
    const original = file("old", "[RD+] 2160p");
    const fresh = file(shape === "same address" ? "old" : "fresh",original.name);
    if (shape === "same address" || shape === "missing bytes") delete fresh.behaviorHints.videoSize;
    if (shape === "reported bytes") delete original.behaviorHints.videoSize;
    if (shape === "one byte") fresh.behaviorHints.videoSize++;
    if (shape === "wrong bytes") fresh.behaviorHints.videoSize /= 2;
    if (shape === "wrong member") fresh.behaviorHints.filename = "show.S01E04.mp4";
    if (shape === "own upload" || shape === "wrong service") {
      original.behaviorHints.bingeGroup = "service|" + "a".repeat(40);
      fresh.behaviorHints.bingeGroup = (shape === "wrong service" ? "other" : "service") + "|" + "b".repeat(40);
    }
    if (shape === "wrong origin") fresh.url = fresh.url.replace("media.invalid","other.invalid");
    if (shape === "expired") fresh.url += "&expires=1000000000";
    const repeated = structuredClone(fresh);
    if (shape === "inconsistent") repeated.behaviorHints.videoSize = 1;
    const job = listing(original, [fresh,repeated]);
    assert.equal(await job.next(),null);
    assert.deepEqual(job.accepted,[]);
    assert.equal(job.recovery.reopen(fresh.url + "#x"),false);
    assert.equal(job.recovery.reopen(original.url),!shape.startsWith("wrong") && !["inconsistent","expired"].includes(shape));
    assert.equal(job.recovery.reopen(original.url),false);
  });
}

test("a release fallback requires one installation and no conflicting unfiltered address", () => {
  const provider = address => address === base;
  const rows = Array.from({length:16}, (_,n) => {
    const row = file("token" + n, "2160p");
    const name = "show.S01E02.2160p.WEB-DL.x264-Team.mp4";
    row.url = row.url.replace(row.behaviorHints.filename,name);
    row.behaviorHints.filename = name;
    return row;
  });
  const groups = [{transportUrl:base,streams:rows}];
  const allowed = listedResumeFiles(groups, episode, provider);
  assert.equal(allowed.size,rows.length);
  assert.ok(rows.every(row => allowed.has(row) === !!playedFile(groups,row,episode)));
  assert.equal(listedResumeFiles([...groups,{transportUrl:base,streams:[]}], episode, provider).size,0);
  assert.equal(listedResumeFiles([{...groups[0],incompleteIdentity:true}], episode, provider).size,0);
  const conflict = {transportUrl:"second",streams:[{...rows[0],title:"another episode"}]};
  assert.equal(listedResumeFiles([...groups,conflict], episode, provider).has(rows[0]),false);
  rows[0].url += "&token=abc";
  conflict.streams[0].url = rows[0].url.replace("sig=token0&token=abc","token=abc&sig=token0");
  assert.equal(listedResumeFiles([...groups,conflict], episode, provider).has(rows[0]),false);
});

test("a resolver without bytes binds the same pack, service, account and both selectors even with a video hash", async () => {
  const original = file("old","2160p"), hints = original.behaviorHints;
  hints.filename = "Show.S01E02.2160p.WEB-DL.H264-Crew.mp4";
  hints.videoHash = "ab".repeat(8);
  delete hints.videoSize;
  original.url = "https://media.invalid/resolve/realdebrid/cfg/" + "a".repeat(40) + "/null/0/" + hints.filename;
  const fresh = {...original,url:original.url + "?sig=new"};
  const groups = [{transportUrl:base,streams:[original]}];
  assert.equal(playedFile(groups,original,episode),undefined);
  assert.match(playedFile(groups,original,episode,Date.now(),"resume"),/^[a-f0-9]{64}$/);
  assert.equal(await listing(original,[fresh]).next(),fresh.url);
  for (const [old,change] of [["realdebrid","torbox"],["/cfg/","/other/"],["a".repeat(40),"b".repeat(40)],
      ["/null/0/","/1/0/"],["/null/0/","/null/1/"],["S01E02","S01E04"],["media.invalid","mirror.invalid"]]) {
    const job = listing(original,[{...fresh,url:fresh.url.replace(old,change)}]);
    assert.equal(await job.next(),null,change);
    assert.equal(job.recovery.reopen(original.url),false,change);
  }
});

test("ambiguous rows after a confirmed rotation can only reopen the latest mounted signature", async () => {
  const first = file("old"), second = file("new");
  const job = listing(first,[second],[file("a"),file("b")]);
  assert.equal(await job.next(),second.url);
  job.recovery.rearm(second.url);
  assert.equal(await job.next(),null);
  assert.equal(job.recovery.reopen(first.url),false);
  assert.equal(job.recovery.reopen(second.url),true);
  assert.equal(job.recovery.reopen(second.url),false);
  assert.deepEqual(job.accepted,[[second,second.url]]);
});

test("an uncredited same-list copy needs exact spelling and agreeing rounded bytes", () => {
  const release = (size,stem = "River.2024",year = "2024") => {
    const filename = stem + ".1080p.WEB-DL.mp4";
    const row = {name:"1080p",url:"https://media.invalid/" + filename,behaviorHints:{filename,videoSize:size}};
    return directRelease(row,null,"River",year,true);
  };
  const before = release(100000000);
  assert.ok(before);
  assert.ok(sameCopy(before,release(100999999)));
  assert.ok(!sameCopy(before,release(102000000)));
  assert.ok(!sameCopy(before,release(100000000,"RIVER.2024")));
  assert.equal(release(undefined),undefined);
  assert.ok(release(100000000,"River.2025"));
  assert.equal(release(100000000,"River.1999"),undefined);
});

test("release matching folds common catalogue letters but still checks the complete title", () => {
  for (const [title,latin] of [["Børgen","Borgen"],["Łuna","Luna"],["Straße","Strasse"],["Kır","Kir"],
    ["Æther","Aether"],["Cœur","Coeur"]]) {
    const filename = latin + ".2024.1080p.WEB-DL.H264-Crew.mp4";
    const row = {name:"1080p",url:"https://media.invalid/" + filename,behaviorHints:{filename}};
    assert.ok(directRelease(row,null,title,"2024"),title);
    assert.equal(directRelease(row,null,title + " II","2024"),undefined);
  }
});

test("only a transient provider refusal can reopen an unchanged mounted file", async () => {
  for (const code of [401,403,404,408,429,503]) {
    const selected = file("current","2160p");
    const recovery = directFileRecovery({selected,episode,groups:[{transportUrl:base,streams:[selected]}],
      current:()=>true,allowed:()=>true,accept:()=>assert.fail("a refusal is not a replacement"),
      refresh:async()=>[{transportUrl:base,streams:[],issue:"HTTP " + code}]});
    assert.equal(await recovery.next(2160,new AbortController().signal,()=>true),null);
    assert.equal(recovery.unavailable(),[408,429,503].includes(code),String(code));
    assert.equal(recovery.reopen(selected.url),[408,429,503].includes(code),String(code));
    assert.equal(recovery.reopen(selected.url),false);
  }
});

test("a reordered duplicate cannot disguise a different member at the same address", async () => {
  const selected = file("current","2160p");
  selected.url += "&token=abc";
  const other = {...selected,url:selected.url.replace("sig=current&token=abc","token=abc&sig=current"),
    behaviorHints:{...selected.behaviorHints,filename:"Show.S01E03.mp4"}};
  assert.equal(playedFile([{transportUrl:base,streams:[selected,other]}],selected,episode),undefined);
  const job = listing(selected,[selected,other]);
  assert.equal(await job.next(),null);
  assert.equal(job.recovery.reopen(selected.url),false);
});

test("a size-line service badge must agree on both named copies", () => {
  const filename = "Show.S01E02.2160p.WEB-DL.H264-Crew.mp4";
  const release = (badge,heading = "") => directRelease({
    name:"2160p",url:"https://media.invalid/" + filename,
    description:heading + "\n" + filename + "\n[" + badge + "] 2.9 GB",
    behaviorHints:{filename,videoSize:3000000000}},episode,"Show",undefined,true);
  const before = release("RD+");
  assert.ok(before);
  assert.equal(sameCopy(before,release("RD+")),true);
  assert.equal(sameCopy(before,release("TB+")),false);
  assert.equal(release("RD"),undefined);
  assert.equal(release("RD+","Show 12").unusual,true);
  assert.equal(release("RD+","Show 02").unusual,false);
});

test("different resolver packs may number an identical named copy differently, never override their own index", () => {
  const filename = "Show.S01E02.2160p.WEB-DL.H264-Crew.mp4";
  const release = (hash,index,bytes = 3000000000,account = "cfg") => directRelease({
    name:"[RD+] 2160p",url:"https://media.invalid/resolve/realdebrid/" + account + "/" +
      hash.repeat(40) + "/null/" + index + "/" + filename,
    behaviorHints:{filename,videoSize:bytes,bingeGroup:"provider|" + hash.repeat(40)}},episode,"Show",undefined,true);
  const before = release("a",0), mirror = release("b",3);
  assert.notEqual(before.key,mirror.key);
  assert.ok(sameCopy(before,mirror));
  assert.ok(!sameCopy(before,release("a",3)));
  assert.ok(!sameCopy(before,release("b",3,3000000001)));
  assert.ok(!sameCopy(before,release("b",3,3000000000,"other")));
});

test("legacy named preferences still rank the original provider without authorizing a different one", async () => {
  const {resumeTier,rememberProvider} = await import("./continueSource.ts");
  const {canonicalJSONHashSync} = await import("./nativeProfileEvents.ts");
  const filename = "Show.S01E02.1080p.WEB-DL.H264-Crew.mp4";
  const row = {name:"1080p",url:"https://media.invalid/" + filename,description:"Audio: English",
    behaviorHints:{filename,videoSize:1234567890}};
  const release = directRelease(row,episode,"Show");
  const mark = (kind,value) => canonicalJSONHashSync([base,value],"continue-source-" + kind + "-v2");
  const key = rememberProvider("a".repeat(64),base,[mark("edition",filename),mark("audio","en"),
    mark("credit","crew"),mark("title",release.subject)].join(":"));
  assert.equal(resumeTier(key,base,row,episode,"Show"),0);
  assert.equal(resumeTier(key,"other",row,episode,"Show",undefined,true,true),undefined);
});


test("resume admits an identical cross-add-on mirror but keeps differing member facts ambiguous", () => {
  const make = (name = "Show.S01E02.1080p.WEB-DL.x264-Crew.mp4", size = 876543210, audio = "English") => ({
    name: "[RD+] 1080p WEB-DL", description: "Audio: " + audio,
    url: "https://media.invalid/copies/" + name + "?sig=same",
    behaviorHints: { filename: name, videoSize: size, bingeGroup: "pack" },
  });
  const first = make(), mirror = { ...make(), name: "[TB+] 1080p WEB-DL" };
  const groups = [{ transportUrl: base, streams: [first] },
    { transportUrl: "https://other.invalid/manifest.json", streams: [mirror] }];
  assert.ok(playedFile(groups, first, episode, Date.now(), "resume", "Show"));
  for (const changed of [
    { ...mirror, behaviorHints: { ...mirror.behaviorHints, filename: mirror.behaviorHints.filename.replace("E02", "E03") } },
    { ...mirror, behaviorHints: { ...mirror.behaviorHints, videoSize: mirror.behaviorHints.videoSize + 1 } },
    { ...mirror, description: "Audio: Italian" },
    { ...mirror, name: "[TB+] 720p WEB-DL" },
    { ...mirror, title: "Show S01E03" },
  ]) {
    assert.equal(playedFile([{ transportUrl: base, streams: [first] },
      { transportUrl: "https://other.invalid/manifest.json", streams: [changed] }], first,
      episode, Date.now(), "resume", "Show"), undefined, JSON.stringify(changed));
  }
  const provider = address => address === base || address === "https://other.invalid/manifest.json";
  assert.equal(listedResumeFiles(groups, episode, provider, "Show").has(first), true);
  assert.equal(listedResumeFiles([{ transportUrl: base, streams: [first] },
    { transportUrl: "https://other.invalid/manifest.json", streams: [{ ...mirror, description: "Audio: Italian" }] }],
    episode, provider, "Show").has(first), false);
});

test("resume infers a proven filename title only for the saved choice and retains year and country vetoes", () => {
  const row = (filename, description = "Audio: English") => ({ name: "[RD+] 1080p WEB-DL", description,
    url: "https://media.invalid/copies/" + filename,
    behaviorHints: { filename, videoSize: 876543210, bingeGroup: "pack" } });
  const translated = row("La.Casa.De.Papel.S01E02.1080p.WEB-DL.x264-Crew.mp4");
  const release = directRelease(translated, episode, "Money Heist", undefined, "resume");
  assert.ok(release);
  assert.match(release.subject, /la casa de papel/);
  assert.equal(directRelease(translated, episode, "Money Heist"), undefined);
  assert.ok(directRelease(row("Office.S01E02.1080p.WEB-DL.x264-Crew.mp4"), episode, "The Office", undefined, "resume"));
  assert.equal(directRelease(row("Office.UK.S01E02.1080p.WEB-DL.x264-Crew.mp4"), episode, "The Office", undefined, "resume"), undefined);
  assert.equal(directRelease(row("Dune.1984.1080p.WEB-DL.x264-Crew.mp4"), null, "Dune", "2021", "resume"), undefined);
  assert.ok(directRelease(row("Dune.Part.One.1080p.WEB-DL.x264-Crew.mp4"), null, "Dune: Part One", undefined, "resume"));
});

test("a printed edition can be remembered without granting the other country or an older film", async () => {
  const {anotherFilmYear, resumeRelease, resumeTier, rememberProvider} = await import("./continueSource.ts");
  const row = filename => ({ name:"[RD+] 1080p WEB-DL", description:"Audio: English",
    url:"https://media.invalid/" + filename, behaviorHints:{ filename, videoSize:876543210 } });
  const file = row("The.Office.US.S01E02.1080p.WEB-DL.x264-Crew.mp4");
  const mirror = country => row("The.Office." + country + ".S01E02.1080p.WEB-DL.x264-Crew.mp4");
  const key = rememberProvider("original",base,resumeRelease(file,episode,"The Office",undefined,"en"));
  assert.equal(resumeTier(key,base,mirror("US"),episode,"The Office"),0);
  assert.equal(resumeTier(key,base,mirror("UK"),episode,"The Office"),undefined);
  assert.equal(directRelease(file,episode,"The Office"),undefined);
  const dune = year => row("Dune." + year + ".1080p.WEB-DL.x264-Crew.mp4");
  assert.equal(anotherFilmYear(dune(1984),"Dune: Part One","2021"),true);
  assert.equal(anotherFilmYear(dune(2021),"Dune: Part One","2021"),false);
  assert.equal(directRelease(dune(1984),null,"Dune: Part One","2021","resume"),undefined);
  assert.ok(directRelease(dune(2021),null,"Dune: Part One","2021","resume"));
});

test("only a plain catalogue row can recover the watched spelling from the same installation", async () => {
  const { resumeRelease, rememberProvider, resumeTier } = await import("./continueSource.ts");
  for (const [title, year, watched, plain, wrong, video] of [
    ["Dune: Part One", "2021", "Dune 2021", "Dune Part One 2021", "Dune Part Two 2021", null],
    ["The Office", "2005", "The Office US", "The Office", "The Office UK", episode],
    ["Marvel's Daredevil", "2015", "Daredevil", "Marvels Daredevil", "Daredevil Born Again", episode],
  ]) {
    function row(name, team = "New", language = "English") {
      const filename = name.replaceAll(" ", ".") + (video ? ".S01E02" : "") + ".1080p.WEB-DL.x264-" + team + ".mp4";
      return { name:"1080p", description:"Audio: " + language, url:"https://media.invalid/" + filename,
        behaviorHints:{ filename, videoSize:876543210 } };
    }
    const original = row(watched, "Crew");
    const key = rememberProvider("file", base, resumeRelease(original, video, title, year, "en"), 1080);
    assert.equal(resumeTier(key, base, original, video, title, year), 0);
    assert.equal(resumeTier(key, base, row(plain), video, title, year), 4, title);
    assert.equal(resumeTier(key, base, row(plain, "New", "Italian"), video, title, year), undefined);
    assert.equal(resumeTier(key, base, row(plain, "Crew"), video, title, year, true, true), undefined);
    assert.equal(resumeTier(key, base, row(wrong), video, title, year), undefined);
    assert.equal(resumeTier(key, base, row(plain), video, title, "1984"), undefined);
  }
});

test("a series remembers its actual release year and media file even without a WEB or BluRay label", async () => {
  const { resumeRelease, rememberProvider, resumeTier } = await import("./continueSource.ts");
  for (const source of ["HDTV", "DVDRip", "HDRip", "HEVC"]) {
    const file = (year, number = "02") => {
      const filename = `Battlestar.Galactica.${year}.S01E${number}.720p.${source}.x264-Crew.mp4`;
      return { name:"720p", description:"Audio: English", url:"https://media.invalid/" + filename,
        behaviorHints:{ filename, videoSize:876543210 } };
    };
    const title = "Battlestar Galactica";
    const saved = resumeRelease(file(2003), episode, title, "2004", "en");
    assert.ok(saved, source);
    const key = rememberProvider("file", base, saved, 720);
    assert.equal(resumeTier(key, base, file(2003), episode, title, "2004"), 0);
    assert.equal(resumeTier(key, base, file(2004), episode, title, "2004"), undefined);
    assert.equal(resumeTier(key, base, file(2003, "03"), episode, title, "2004"), undefined);
    assert.equal(resumeRelease(file(1978), episode, title, "2004", "en"), undefined);
  }
});

test("a bracketed listing tag does not replace the team in a saved release", () => {
  const filename = "Show.S01E02.1080p.WEB-DL.x264-MARLOW[TGx].mp4";
  const row = { name: "[RD+] 1080p WEB-DL", description: "Audio: English", url: "https://media.invalid/" + filename,
    behaviorHints: { filename, videoSize: 876543210, bingeGroup: "pack" } };
  const release = directRelease(row, episode, "Show", undefined, "resume");
  assert.equal(release?.credit, "marlow");
  const plain = { ...row, behaviorHints: { ...row.behaviorHints, filename: filename.replace("[TGx]", "") },
    url: row.url.replace("[TGx]", "") };
  assert.equal(directRelease(plain, episode, "Show", undefined, "resume")?.credit, "marlow");
});

function resumeCopy(name, label = "[RD+] 1080p", size = 876543210) {
  const filename = name + ".mp4";
  return { name: label, description: "Audio: English", url: "https://media.invalid/" + filename,
    behaviorHints: { filename, videoSize: size } };
}

test("an explicit uncached proxy cannot shadow the cached copy or stand in for it", async () => {
  const { preferredFile } = await import("./continueSource.ts");
  for (const video of [episode, null]) {
    const title = video ? "Show" : "Film";
    const name = (video ? "Show.S01E02" : "Film.2023") + ".1080p.WEB-DL.x264-Team";
    const proxy = (mark, route) => {
      const row = resumeCopy(name, mark);
      delete row.behaviorHints.videoSize;
      row.url = "https://media.invalid/api/v1/proxy/e.auth." + route + "/" + row.behaviorHints.filename;
      return row;
    };
    const ready = proxy("[RD+] 1080p", "ready");
    const group = (...streams) => [{ transportUrl: base, streams }];
    const key = playedFile(group(ready), ready, video, Date.now(), "resume", title);
    assert.ok(key);
    for (const label of ["[RD Download]", "[RD+] ⬇", "[TB+] Uncached", "[PM+] Cache miss", "[RD+] Not ready"]) {
      const away = proxy(label, "waiting");
      for (const rows of [[away, ready], [ready, away]]) {
        const groups = group(...rows);
        assert.deepEqual([...listedResumeFiles(groups, video, () => true, title)], [ready], label);
        assert.equal(playedFile(groups, ready, video, Date.now(), "resume", title), key);
        assert.equal(preferredFile(groups, key, video, () => true, "resume", title), ready);
      }
      assert.equal(playedFile(group(away), away, video, Date.now(), "resume", title), undefined);
      assert.equal(listedResumeFiles(group(away), video, () => true, title).size, 0);
    }
    for (const label of ["[RD+] 1080p", "1080p"]) {
      const ambiguous = group(proxy(label, "other"), ready);
      assert.equal(listedResumeFiles(ambiguous, video, () => true, title).size, 0);
      assert.equal(playedFile(ambiguous, ready, video, Date.now(), "resume", title), undefined);
    }
  }
});

test("an unchanged SD file can renew after decoding at 576 lines, without lowering an HD floor", async () => {
  const selected = file("old", "480p");
  const fresh = file("new", "480p");
  for (const height of [480, 540, 576]) assert.equal(await listing(selected, [fresh]).next(height), fresh.url);
  for (const height of [720, 1080]) assert.equal(await listing(selected, [fresh]).next(height), null);
  assert.equal(await listing(file("old", "360p"), [file("new", "360p")]).next(480), null);
});

test("a dated show can name a pack or clip without hiding a real one", async () => {
  const { matchesDirectFile } = await import("./streamRanking.ts");
  for (const [name, stamp] of [["Wolf Pack", "2023"], ["Trailer Park Boys", "2001"], ["Extras", "2005"]]) {
    const prefix = name.replaceAll(" ", ".") + "." + stamp;
    const release = (suffix = "") => resumeCopy(prefix + ".S01E02" + suffix + ".1080p.WEB-DL.x264-Team");
    const row = release();
    assert.ok(matchesDirectFile(row, episode, "renewal", undefined, name), name);
    assert.ok(directRelease(row, episode, name, stamp, "resume"), name);
    for (const suffix of [".Trailer", ".Pack", ".Extras"]) {
      assert.equal(matchesDirectFile(release(suffix), episode, "renewal", undefined, name), false);
    }
    assert.equal(directRelease(row, episode, name, "1971", "resume"), undefined);
    assert.equal(matchesDirectFile(row, episode, "renewal", undefined, "Other"), false);
  }
});

test("Camera title · unknown episode captions before a normal source are not camera labels", async () => {
  const { rememberProvider, resumeTier, resumeRelease } = await import("./continueSource.ts");
  const base = "https://fixture.invalid/manifest.json";
  const saved = (file, video, title) => rememberProvider("file", base,
    resumeRelease(resumeCopy(file + ".1080p.WEB-DL.x264-Crew"), video, title, "2023", "en"), 1080);
  const clear = saved("Show.S01E02", episode, "Show");
  const tier = label => resumeTier(clear, base, resumeCopy("Show.S01E02." + label + ".x264-Other"), episode, "Show", "2023");
  for (const word of ["The.Cam", "Cam.Girl", "TS", "TC", "The.Screener", "PDVD", "Workprint"]) {
    assert.equal(tier(word + ".1080p.WEB-DL"), 4, word);
    assert.equal(tier("1080p.WEB-DL." + word), undefined, word);
  }
  for (const label of ["HDCAM", "HDTS", "HDTC", "HQCAM"])
    assert.equal(tier(label + ".1080p.WEB-DL"), undefined, label);
  assert.equal(tier("The.Cam.1080p"), undefined);
  assert.equal(resumeTier(saved("Film.2023", null, "Film"), base,
    resumeCopy("Film.2023.The.Cam.1080p.WEB-DL.x264-Other"), null, "Film", "2023"), undefined);
});

test("camera copies of other teams require a camera recording on the watched release", async () => {
  const { resumeRelease, rememberProvider, resumeTier } = await import("./continueSource.ts");
  for (const video of [episode, null]) {
    const prefix = video ? "Show.S01E02" : "Film.2023";
    const title = video ? "Show" : "Film";
    const row = (tag, team = "Crew") => resumeCopy(prefix + ".1080p." + tag + ".x264-" + team);
    const saved = original => rememberProvider("file", base, resumeRelease(original, video, title, "2023", "en"), 1080);
    const tier = (key, next) => resumeTier(key, base, next, video, title, "2023");
    const clear = saved(row("WEB-DL"));
    const camera = saved(row("HDCAM"));
    assert.equal(tier(clear, row("WEB-DL", "Other")), 4);
    assert.equal(tier(clear, row("HDCAM")), 2);
    assert.equal(tier(camera, row("HDCAM", "Other")), 4);
    assert.equal(tier(camera, row("WEB-DL", "Other")), 4);
    for (const word of ["CAM", "CAMRip", "HDCAM", "HDTS", "TeleSync", "HDTC", "Telecine", "Screener", "DVDSCR", "Workprint"]) {
      assert.equal(tier(clear, row(word, "Other")), undefined, word);
      assert.equal(tier(clear, resumeCopy(prefix + ".1080p.WEB-DL." + word)), undefined, word);
    }
  }
  for (const caption of ["Cam", "The Cam", "Cam Girl", "TS", "Screener"]) {
    const titled = { ...episode, title: caption };
    const source = team => resumeCopy("Show.S01E02." + caption.replaceAll(" ", ".") + ".1080p.WEB-DL.x264-" + team);
    const key = rememberProvider("file", base, resumeRelease(source("Crew"), titled, "Show", "2023", "en"), 1080);
    assert.equal(resumeTier(key, base, source("Other"), titled, "Show", "2023"), 4, caption);
    assert.equal(resumeTier(key, base, resumeCopy("Show.S01E02.1080p.HDCAM.x264-Other"), titled, "Show", "2023"), undefined, caption);
  }
  const film = team => resumeCopy("Cam.2018.1080p.WEB-DL.x264-" + team);
  const original = rememberProvider("file", base, resumeRelease(film("Crew"), null, "Cam", "2018", "en"), 1080);
  assert.equal(resumeTier(original, base, film("Other"), null, "Cam", "2018"), 4);
});

test("only the saved catalogue, year and episode can bridge a new spelling", async () => {
  const { resumeRelease, rememberProvider, resumeTier } = await import("./continueSource.ts");
  for (const [title, year, alias, plain, video] of [
    ["Money Heist", "2017", "La.Casa.de.Papel", "Money.Heist", episode],
    ["Battlestar Galactica", "2004", "Battlestar.Galactica.2003", "Battlestar.Galactica", episode],
    ["The Paper Lighthouse", "2023", "Paper.Lighthouse", "The.Paper.Lighthouse", episode],
    ["Léon: The Professional", "1994", "Leon.1994", "Leon.The.Professional.1994", null],
  ]) {
    const row = (prefix, team = "Other", number = "02") =>
      resumeCopy(prefix + (video ? ".S01E" + number : "") + ".1080p.WEB-DL.x264-" + team);
    const original = row(alias, "Crew");
    const key = rememberProvider("file", base, resumeRelease(original, video, title, year, "en"), 1080);
    assert.equal(resumeTier(key, base, original, video, title, year), 0);
    assert.equal(resumeTier(key, base, row(plain), video, title, year), 4, title);
    assert.equal(resumeTier(key, base, row(plain), video, title, year, true, true), undefined);
    assert.equal(resumeTier(key, base, row("Unrelated.1994"), video, title, year), undefined);
    assert.equal(resumeTier(key, base, { ...row(plain), description: "Audio: Spanish" }, video, title, year), undefined);
    if (video) {
      const next = { id: "show:1:3", season: 1, episode: 3 };
      const offered = row(plain, "Crew", "03");
      assert.equal(resumeTier(key, base, offered, video, title, year), undefined);
      assert.equal(resumeTier(key, base, offered, next, title, year), undefined);
      assert.equal(resumeTier(key, base, offered, next, title, year, true, false, "", video), 2);
    }
  }
});

test("reopening an earlier episode uses its own file even when Home shows the later card", async t => {
  const { setup, series } = await import("./continuePlayback.fixtures.mjs");
  const [first, second, third] = series.videos.map(video => video.id);
  const initial = await setup(t, series, second);
  const oldFile = "a".repeat(64), newFile = "b".repeat(64);
  initial.store.recordProgress({ ...series, resumeId: second }, 63, 260, () => true, oldFile);
  initial.store.recordProgress({ ...series, resumeId: third }, 32, 260, () => true, newFile);
  const restored = await setup(t, series, second, false, null, null, initial.local);
  assert.equal(restored.store.continueWatching().filter(row => row.id === series.id).length, 1);
  assert.equal(restored.store.cwSource(series.type, series.id, second), oldFile);
  assert.equal(restored.store.cwSource(series.type, series.id, third), newFile);
  assert.equal(restored.store.cwSource(series.type, series.id, first), undefined);
  assert.equal(restored.store.cwSource(series.type, "tt999", second), undefined);
});

test("a full local history keeps catalogue witnesses across reload and hides them from shared progress", async t => {
  const { rememberProvider, resumeRelease } = await import("./continueSource.ts");
  const { setup, movie } = await import("./continuePlayback.fixtures.mjs");
  const initial = await setup(t, movie);
  const row = resumeCopy("Leon.1994.1080p.WEB-DL.x264-Team");
  const release = resumeRelease(row, null, "Léon: The Professional", "1994", "en");
  const key = rememberProvider("a".repeat(64), base, release, 2160);
  assert.match(key, /:v[0-9a-f]{64}:h2160$/);
  assert.equal(key.includes("Leon"), false);
  const older = "b".repeat(64);
  const oldItem = { ...movie, id: "tt990" };
  initial.store.recordProgress(oldItem, 43, 120, () => true, older);
  initial.store.recordProgress(movie, 43, 120, () => true, key);
  assert.equal(initial.store.cwSource(movie.type, movie.id, movie.id), key);
  assert.equal(initial.store.cwSource(oldItem.type, oldItem.id, oldItem.id), older);
  for (let n = 1; n < 40; n++) {
    initial.store.recordProgress({ ...movie, id: "tt88" + n }, 43, 120, () => true, key);
  }
  const restored = await setup(t, movie, movie.id, false, null, null, initial.local);
  assert.equal(restored.store.cwSource(movie.type, movie.id, movie.id), key);
  assert.equal(restored.store.cwSource(movie.type, "tt8839", "tt8839"), key);
  assert.equal(JSON.stringify(restored.store.webProgressEntries()).includes(key), false);
  for (const invalid of [key.replace(":v", ":v1"), key.replace(":v", ":x"), key + ":h720"]) {
    restored.store.recordProgress(movie, 52, 120, () => true, invalid);
    assert.equal(restored.store.cwSource(movie.type, movie.id, movie.id), undefined);
  }
});
