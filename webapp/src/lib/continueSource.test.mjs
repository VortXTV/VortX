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
const { directFileRecovery, directRelease, playedFile } = await import("./continueSource.ts");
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
