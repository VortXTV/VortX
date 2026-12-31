import test from "node:test";
import assert from "node:assert/strict";
import { deferred } from "./auth-adoption.fixtures.mjs";
import { tick, movie, series, setup, rememberPlay, refreshFile, namedRow } from "./continuePlayback.fixtures.mjs";

for (const meta of [series, movie]) for (const shape of [
  "same", "no group", "no bytes", "no label", "per file", "square team", "no team", "no file hint", "size badge",
  "alternate", "mismatched title", "bonus", "wrong address", "raw torrent", "other duration",
  "opaque token", "opaque hex", "opaque uuid", "opaque number", "opaque wrong address", "opaque no size",
  "opaque different member", "opaque wrong size", ...(meta === series ? ["opaque numbered"] : []),
]) {
  test("only the named installed edition can repair a failed first source (" + meta.type + ", " + shape + ")", async t => {
    const f = await setup(t, meta);
    const rows = [1, 2].map(slot => {
      const row = namedRow(meta === series, slot,
        shape === "alternate" ? (meta === series ? "Seaside.1x02" : "River") : undefined,
        shape === "per file" ? "provider|" + String(slot).repeat(32) : "pack",
        shape === "square team" ? "[Crew]" : shape === "no team" ? "" : "-Crew");
      if (shape === "no group" || shape === "no bytes") delete row.behaviorHints.bingeGroup;
      if (shape === "no bytes") delete row.behaviorHints.videoSize;
      if (shape.startsWith("opaque")) {
        const end = shape === "opaque hex" ? String(slot).repeat(32) :
          shape === "opaque uuid" ? "ff121113-2016-4444-9393-" + String(slot).repeat(12) :
          shape === "opaque number" ? String(800 + slot) :
          shape === "opaque numbered" ? "stream-S01E02" : "token" + slot;
        row.url = "https://media.invalid/dl/" + (shape === "opaque numbered" ? slot + "/" : "") + end;
        if (slot === 2 && shape === "opaque wrong address") row.url += meta === series ? "/stream-S01E03" : "/River.2010.mp4";
        if (slot === 2 && shape === "opaque no size") delete row.behaviorHints.videoSize;
        if (slot === 2 && shape === "opaque wrong size") row.behaviorHints.videoSize *= 2;
        if (slot === 2 && shape === "opaque different member") {
          row.description = row.description.replace("720p", "REPACK.720p");
          row.behaviorHints.filename = row.behaviorHints.filename.replace("720p", "REPACK.720p");
        }
      }
      if (shape === "no label") delete row.description;
      if (shape === "no file hint") delete row.behaviorHints.filename;
      if (shape === "size badge") row.description += "\n[RD+] 835 MB";
      return row;
    });
    if (shape === "mismatched title") rows[1].description += "\n" + meta.name + " III 720p";
    if (shape === "bonus") rows[1].description += "\nSneak peek";
    if (shape === "wrong address") rows[1].url = rows[1].url.replace("S01E02", "S01E05").replace("2024","1999");
    if (shape === "raw torrent") rows[1].infoHash = "f".repeat(40);
    if (shape === "other duration") rows[1].behaviorHints.videoSize = 10000000;
    f.streams = rows;
    await f.click();
    assert.equal(f.plays.length, 1);
    const { url, options } = f.plays[0];
    const refused = ["mismatched title", "bonus", "wrong address", "raw torrent", "other duration",
      "opaque wrong address", "opaque no size", "opaque different member", "opaque wrong size"].includes(shape);
    const other = rows.find(row => row.url !== url);
    if (refused) assert.equal(url, rows[0].url);
    assert.deepEqual(options.continuity.copies?.(0, 0, "en") ?? [], refused ? [] : [other.url]);
  });
}

for (const problem of ["remake","unlabelled remake","Promo","Sneak.Peek","wrong description","trailer on exact",
                       "foreign file on exact","predecessor","proper","same filename"]) {
  test("Home binds the saved film and checks the listing before a shortcut (" + problem + ")", async t => {
    const file = "River.2024.720p.WEB-DL.x264-Crew.mp4";
    const original = {name:"[RD+] 720p WEB-DL", description:"Audio: English",
      url:"https://media.invalid/first/" + file + "?sig=old",
      behaviorHints:{filename:file,videoSize:876543210,bingeGroup:"service|"+"a".repeat(40)}};
    const before = await rememberPlay(t,movie,original);
    const f = await setup(t,movie,undefined,false,null,null,before.local);
    const item = structuredClone(original);
    if (problem.endsWith("remake")) item.behaviorHints.filename = file.replace("2024","1999");
    else if (problem === "Promo" || problem === "Sneak.Peek") item.behaviorHints.filename = file.replace("720p",problem+".720p");
    else if (problem === "predecessor") item.behaviorHints.filename = file.replace(".2024",".II.2024");
    else if (problem === "proper") item.behaviorHints.filename = file.replace("720p","PROPER.720p");
    else if (problem === "wrong description") item.description += "\nRiver (1999)";
    else if (problem === "trailer on exact") item.description += "\nOfficial trailer";
    else if (problem === "foreign file on exact") item.description += "\nOther.2024.720p.WEB-DL.x264-Crew.mp4";
    if (problem === "unlabelled remake") delete item.description;
    item.url = "https://media.invalid/first/" + item.behaviorHints.filename + "?sig=fresh";
    if (!problem.endsWith("on exact") && problem !== "same filename") item.behaviorHints.videoSize++;
    f.streams = [item];
    await f.click();
    if (["same filename","proper"].includes(problem)) {
      assert.equal(f.plays[0]?.url,item.url);
      assert.equal(f.plays[0]?.options.startSeconds,43);
    } else assert.equal(f.plays.length,0,"a changed film or promo requires an explicit choice");
  });
}

for (const meta of [series,movie]) for (const bytes of [true,false]) {
  test("Home rechecks a resolver member on a fresh signature and retains the saved position (" + meta.type + ", bytes " + bytes + ")", async t => {
    const row = (signature,team = "-Crew",audio = "English",account = "cfg") => {
      const copy = namedRow(meta === series,1,undefined,"service|main",team);
      copy.url = "https://media.invalid/resolve/realdebrid/" + account + "/" + "a".repeat(40) +
        "/null/0/" + copy.behaviorHints.filename + "?sig=" + signature;
      copy.description = "Audio: " + audio;
      if (!bytes) delete copy.behaviorHints.videoSize;
      return copy;
    };
    const before = await rememberPlay(t,meta,row("previous"));
    const f = await setup(t,meta,undefined,false,null,null,before.local);
    const next = row("fresh");
    f.streams = [row("unrelated","-Other","Italian"),row("account","-Crew","English","elsewhere"),next];
    await f.click();
    assert.equal(f.plays[0]?.url,next.url);
    assert.equal(f.plays[0].options.startSeconds,43);
    assert.doesNotMatch(JSON.stringify([...f.local.values].filter(([key])=>key.startsWith("vortx.web.continue-source."))),
      /Crew|realdebrid|previous|media\.invalid|cfg/);
    f.streams = [row("renewed")];
    assert.equal(await refreshFile(f.plays[0].options),f.streams[0].url);
  });
}

for (const [meta,title] of [[series,"Wolf Pack"],[series,"Extras"],[series,"Trailer Park Boys"],
  [series,"Interview with the Vampire"],[movie,"The Interview"],[movie,"A Complete Unknown"],[movie,"Bonus Track"]]) {
  test("Home and measured copies retain an exact catalogue title (" + title + ")", async t => {
    const item = {...meta,name:title};
    const row = n => namedRow(meta === series,n,title.replaceAll(" ",".") + (meta === series ? ".S01E02" : ".2024"),
      "provider|" + String(n).repeat(32));
    const before = await rememberPlay(t,item,row(1));
    const f = await setup(t,item,undefined,false,null,null,before.local);
    const [first,second] = [row(2),row(3)];
    f.streams = [first,second];
    await f.click();
    assert.equal(f.plays[0]?.options.startSeconds,43);
    const {url,options} = f.plays[0];
    assert.ok(options.directRecovery,title);
    const other = url === first.url ? second : first;
    assert.deepEqual(options.continuity.copies?.(1280,720,"en"),[other.url],title);
  });
}

for (const meta of [series, movie]) for (const initial of [1, 2]) {
  test("a named file on two mirrors needs no group to keep its position: " + meta.type + " " + initial, async t => {
    const copies = [1, 2].map(slot => {
      const row = namedRow(meta === series, 1);
      row.url = row.url.replace("/copy/1/", "/mirror/" + slot + "/");
      delete row.behaviorHints.bingeGroup;
      return row;
    });
    const before = await setup(t, meta);
    before.streams = copies.slice(0, initial);
    await before.click();
    const { url, options } = before.plays[0];
    options.continuity.measured(1280, 720);
    options.onSourceOutcome(url, { kind: "played", width: 1280, height: 720 });
    const key = options.continueSource(url);
    assert.ok(key);
    before.store.recordProgress(options.item, 43, 120, options.continuity.current, key);
    const f = await setup(t, meta, undefined, false, null, null, before.local);
    const other = namedRow(meta === series, 7, undefined, "other", "-Other");
    other.description = other.description.replace("English", "Italian");
    f.streams = [other, ...copies];
    await f.click();
    assert.ok(copies.some(row => row.url === f.plays[0]?.url));
    assert.equal(f.plays[0].options.startSeconds, 43);
  });
}

for (const meta of [series, movie]) for (const kind of [
  "key", "service", "pack", "preferred", "translated", "removed", "removed unlabelled",
  "removed foreign", "other episode", "empty",
]) {
  test("Home keeps its local position across a changed listing (" + meta.type + ", " + kind + ")", async t => {
    const first = namedRow(meta === series, 1);
    if (["key","service","pack"].includes(kind)) {
      first.url = "https://media.invalid/resolve/realdebrid/cfg/" + "a".repeat(40) + "/null/0/" + first.behaviorHints.filename;
    }
    const before = await rememberPlay(t, meta, first, "en");
    const item = kind === "translated" ? { ...meta, name: meta === series ? "Le littoral" : "La rivière" } : meta;
    const removed = kind.startsWith("removed");
    const f = await setup(t, item, undefined, false, null, null, before.local,
      removed ? "https://replacement.invalid/manifest.json" : undefined);
    const next = removed ? namedRow(meta === series, 2, undefined, "new-pack", "-Other") : { ...first };
    if (kind === "key") next.url = first.url.replace("/cfg/", "/newKey/");
    if (kind === "service") next.url = first.url.replace("/realdebrid/", "/torbox/");
    if (kind === "pack") next.url = first.url.replace("a".repeat(40) + "/null/0/", "b".repeat(40) + "/1/8/");
    if (kind === "other episode") next.url += meta === series ? "?episode=3" : "?file=River.2012.720p.mp4";
    if (kind === "removed foreign") next.description = next.description.replace("English", "Italian");
    if (kind === "removed unlabelled") delete next.description;
    if (kind === "preferred") {
      document.documentElement.style = { setProperty() {}, removeProperty() {} };
      const { updateSettings } = await import("./settings.ts" + f.query);
      updateSettings({ preferredQuality: 480 });
    }
    f.streams = kind === "empty" ? [] : [next];
    await f.click();
    if (["removed foreign", "other episode", "empty"].includes(kind)) {
      assert.equal(f.plays.length, 0);
      assert.match(f.host.innerHTML, /Resume · 0:43/);
    } else {
      assert.equal(f.plays.length, 1);
      assert.equal(f.plays[0].url, next.url);
      assert.equal(f.plays[0].options.startSeconds, 43);
    }
  });
}

test("Home never substitutes a resolver row from another service, account or member", async t => {
  const original = namedRow(true,1);
  original.url = "https://media.invalid/resolve/realdebrid/cfg/" + "a".repeat(40) +
    "/null/0/" + original.behaviorHints.filename;
  const before = await rememberPlay(t,series,original);
  const f = await setup(t,series,undefined,false,null,null,before.local);
  f.streams = [["/cfg/","/elsewhere/"],["/realdebrid/","/torbox/"],["/null/0/","/null/1/"]]
    .map(([from,to])=>({...original,url:original.url.replace(from,to)}));
  await f.click();
  assert.equal(f.plays.length,0);
});

for (const meta of [series, movie]) for (const state of ["temporary", "persistent", "untagged", "viewer", "same release", "denied"]) {
  test("Home keeps the watched listing when another team replies (" + meta.type + ", " + state + ")", async t => {
    const before = await rememberPlay(t, meta, namedRow(meta === series, 1));
    const other = namedRow(meta === series, 2, undefined, "another-pack", state === "same release" ? "-Crew" : "-Other");
    const backup = state === "persistent" || state === "untagged";
    if (state === "untagged") other.description = other.behaviorHints.filename;
    const f = await setup(t, meta, undefined, false, null, null, before.local, undefined, [], [[other]]);
    const preferred = namedRow(meta === series, 3);
    f.streams = [preferred];
    const read = globalThis.fetch;
    let requests = 0, others = 0;
    globalThis.fetch = (url, options) => {
      if (new URL(url).pathname.includes("/stream/")) {
        if (new URL(url).hostname !== "fixture.invalid") others++;
        else if (++requests === 1 || backup) return Promise.resolve(new Response(null, { status: state === "denied" ? 403 : 503 }));
      }
      return read(url, options);
    };
    t.after(() => { globalThis.fetch = read; });
    t.mock.timers.enable({ apis: ["setTimeout"] });
    await f.click();
    if (state === "same release") assert.equal(f.plays[0]?.url, other.url);
    else assert.equal(f.plays.length, 0);
    if (state === "viewer") f.local.setItem("vortx.web.activeProfile.v1", "other");
    for (const delay of [1500,5000]) {
      t.mock.timers.tick(delay);
      await tick();
    }
    assert.equal(requests, state === "temporary" || backup ? 2 : 1);
    assert.equal(others, 1);
    if (state === "temporary" || backup) {
      assert.equal(f.plays[0]?.url, backup ? other.url : preferred.url);
      assert.equal(f.plays[0].options.startSeconds, 43);
    }
    assert.equal(f.plays.length, backup || ["temporary","same release"].includes(state) ? 1 : 0);
  });
}

for (const meta of [series,movie]) for (const change of [
  "reconfigured", "unavailable", "denied", "sign in", "not found", "unrelated reply", "denied repack", "denied lower",
  "denied torrent", "empty", "original wins", "other team", "episode or year", "lower", "duplicate",
  "foreign", "strict foreign", "strict unknown", "hide unknown", "hidden", "hidden original", "viewer",
]) {
  test("fresh installed release selection (" + meta.type + ", " + change + ")", async t => {
    const original = namedRow(meta === series,1);
    const before = await rememberPlay(t,meta,original);
    const alt = namedRow(meta === series,2,undefined,"another-pack",change === "other team" ? "-Other" : "-Crew");
    const edit = (from,to) => {
      alt.url = alt.url.replace(from,to);
      alt.description = alt.description.replace(from,to);
      alt.behaviorHints.filename = alt.behaviorHints.filename.replace(from,to);
      alt.name = alt.name.replace(from,to);
    };
    if (change === "lower" || change === "denied lower") edit("720p","480p");
    if (change === "denied repack") edit(".720p", ".REPACK.720p");
    if (change === "denied torrent") { delete alt.url; alt.infoHash = "a".repeat(40); alt.fileIdx = 0; }
    if (change === "episode or year") edit(meta === series ? "S01E02" : "2024",meta === series ? "S01E03" : "1999");
    if (change.endsWith("foreign")) edit("English","Italian");
    if (change.endsWith("unknown")) delete alt.description;
    const other = change === "reconfigured" ? [] : change === "duplicate" ? [[alt],[{...alt,name:"conflict"}]] : [[alt]];
    const f = await setup(t,meta,undefined,false,null,null,before.local,
      change === "reconfigured" ? "https://new.invalid/manifest.json" : undefined,[],other);
    document.documentElement.style = { setProperty() {}, removeProperty() {} };
    const {updateSettings} = await import("./settings.ts" + f.query);
    const hidden = change === "hidden" || change === "hidden original";
    if (hidden) updateSettings({hideWords:"omit"});
    if (change.startsWith("strict")) updateSettings({audioLang:"en",preferredAudioOnly:true});
    if (change === "hide unknown") {
      const {sourcePreferenceEditor} = await import("./sourcePreferences.ts" + f.query);
      sourcePreferenceEditor().toggle("hideUnknownAudio");
    }
    const own = namedRow(meta === series,3);
    if (change === "hidden original") own.description += "\nomit";
    if (change === "hidden") alt.description += "\nomit";
    f.streams = change === "reconfigured" ? [alt] : ["original wins","hidden original"].includes(change) ? [own] : [];
    if (change === "unrelated reply") f.streams = [namedRow(meta === series, 4, undefined, "replacement", "-Else")];
    const status = change.startsWith("denied") ? 403 : { "sign in": 401, "not found": 404, unavailable: 503 }[change];
    if (status) {
      const read = globalThis.fetch;
      globalThis.fetch = (url,options) => new URL(url).hostname === "fixture.invalid" && new URL(url).pathname.includes("/stream/") ?
        Promise.resolve(new Response(null, { status })) : read(url,options);
    }
    if (change === "viewer") {
      const pending = deferred();
      f.streams = pending.promise;
      await f.click();
      f.local.setItem("vortx.web.activeProfile.v1","other");
      pending.resolve([]);
      await tick();
    } else await f.click();
    if (["reconfigured","unavailable","empty","original wins","foreign","strict unknown","denied","sign in","not found","unrelated reply"].includes(change)) {
      assert.equal(f.plays[0]?.url,change === "original wins" ? own.url : alt.url);
      assert.equal(f.plays[0].options.startSeconds,43);
      assert.notEqual(f.plays[0].url,original.url);
    } else assert.equal(f.plays.length,0);
  });
}

for (const meta of [series, movie]) for (const only of [false, true]) {
  test("a bilingual file with no reported track beats a reissue (only preferred " + only + ", " + meta.type + ")", async t => {
    const bilingual = slot => {
      const row = namedRow(meta === series, slot);
      row.description += ", French";
      return row;
    };
    const before = await rememberPlay(t, meta, bilingual(1));
    const f = await setup(t, meta, undefined, false, null, null, before.local);
    if (only) {
      document.documentElement.style = { setProperty() {}, removeProperty() {} };
      const { updateSettings } = await import("./settings.ts" + f.query);
      updateSettings({ audioLang: "en", preferredAudioOnly: true });
    }
    const repack = namedRow(meta === series, 2);
    repack.url = repack.url.replace(".720p", ".REPACK.720p");
    repack.behaviorHints.filename = repack.url.split("/").at(-1);
    repack.description = repack.behaviorHints.filename + "\nAudio: Italian";
    const fresh = bilingual(3);
    f.streams = [repack, fresh];
    await f.click();
    assert.equal(f.plays[0]?.url, fresh.url);
    assert.equal(f.plays[0].options.startSeconds, 43);
  });
}

for (const claim of ["WEB-DL.H.264", "HDTV.x264", "DVDRip.x264", "480p.WEB-DL", "4K.WEB-DL", "UHD.WEB-DL"]) {
  test("resume the same file when its label differs from the decoded frame (" + claim + ")", async t => {
    const row = namedRow(true, 1);
    const file = row.behaviorHints.filename.replace("720p.WEB-DL.x264", claim);
    row.name = "[RD+] " + claim;
    row.description = file + "\nAudio: English";
    row.url = "https://media.invalid/copy/1/" + file;
    row.behaviorHints.filename = file;
    const before = await rememberPlay(t, series, row);
    const f = await setup(t, series, undefined, false, null, null, before.local);
    f.streams = [structuredClone(row)];
    await f.click();
    assert.equal(f.plays.length, 1);
    assert.equal(f.plays[0].url, row.url);
    assert.equal(f.plays[0].options.startSeconds, 43);
  });
}

for (const change of ["same provider", "cross provider", "torrent", "measured floor"]) {
  test("an automatic resume keeps the watched picture and link transport (" + change + ")", async t => {
    const original = namedRow(true,1);
    const before = await rememberPlay(t,series,original);
    if (change === "measured floor") {
      const {url,options} = before.plays[0];
      options.onSourceOutcome(url,{kind:"played",width:1920,height:1080});
      const key = options.continueSource(url);
      assert.match(key,/:h1080$/);
      before.store.recordProgress(options.item,44,120,options.continuity.current,key);
    }
    const next = namedRow(true,2);
    const lower = {...next,name:"480p WEB-DL",description:next.description.replace("720p","480p"),
      behaviorHints:{...next.behaviorHints,filename:next.behaviorHints.filename.replace("720p","480p")},
      url:next.url.replace("720p","480p")};
    const f = await setup(t,series,undefined,false,null,null,before.local,
      change === "cross provider" ? "https://replacement.invalid/manifest.json" : undefined);
    f.streams = change === "torrent" ? [{name:"1080p",infoHash:"a".repeat(40),fileIdx:0}] :
      change === "measured floor" ? [next] : [lower];
    await f.click();
    assert.equal(f.plays.length,0);
  });
}

for (const shape of ["only wrong","both","one year","missing year","address","printed","numeric title"]) {
  test("automatic film choice checks the year directly after the complete title (" + shape + ")", async t => {
    const title = shape === "numeric title" ? "River 1999" : "River";
    const meta = {...movie,name:title,releaseInfo:shape === "missing year" ? undefined : "2024"};
    const f = await setup(t,meta);
    const name = title.replaceAll(" ",".");
    const wrong = namedRow(false,1,name + (shape === "one year" ? ".2023" : ".1998"));
    if (shape === "address" || shape === "printed") delete wrong.behaviorHints.filename;
    if (shape === "address") delete wrong.description;
    if (shape === "printed") wrong.url = "https://media.invalid/generic.mp4";
    const right = namedRow(false,2,name + ".2024");
    f.streams = shape === "both" ? [wrong,right] : [wrong];
    await f.click();
    const expected = shape === "both" ? right : ["one year","missing year"].includes(shape) ? wrong : undefined;
    assert.equal(f.plays[0]?.url,expected?.url);
    await f.detail.openDetail(f.host,f.addons,meta.type,meta.id);
    await tick();
    const watch = f.host.querySelector('[data-action="play-best"]');
    assert.equal(!!watch,!!expected);
    if (watch) {
      await f.detail.handleDetailClick(watch);
      assert.equal(f.plays.at(-1)?.url,expected.url);
    }
  });
}

for (const mode of ["repeat", "conflict", "translated", "short heading"]) {
  test("one remembered release across installed add-ons (" + mode + ")", async t => {
    const episodic = mode !== "short heading";
    const meta = episodic ? series : {...movie,name:"River: Part One",releaseInfo:"2024"};
    const stem = !episodic ? "River.2024" : mode === "translated" ? "Playa.S01E02" : "Seaside.S01E02";
    const original = namedRow(episodic,1,stem);
    const before = await rememberPlay(t,meta,original);
    const renewed = structuredClone(original);
    renewed.url = renewed.url.replace("/copy/1/", "/copy/2/");
    const duplicate = structuredClone(renewed);
    if (mode === "conflict") duplicate.description = duplicate.description.replace("S01E02","S01E03");
    const extra = episodic ? [[renewed],[duplicate]] : [[namedRow(false,3,"River.1998")],[renewed]];
    const f = await setup(t,meta,undefined,false,null,null,before.local,undefined,[],extra);
    f.streams = [];
    await f.click();
    if (mode === "conflict") assert.equal(f.plays.length,0);
    else {
      assert.equal(f.plays[0]?.url,renewed.url);
      assert.equal(f.plays[0]?.options.startSeconds,43);
    }
  });
}

test("Continue Watching accepts only complete old and current source choices", async t => {
  const f = await setup(t,movie);
  const source = n => Array.from({length:n},(_,i)=>String(i+1).repeat(64)).join(":");
  let index = 0;
  for (const [count,tag,valid] of [[1,"",true],[2,"",true],[3,"",true],[6,"",true],
    [2,":h720",true],[6,":h2160",true],[3,":h720",false],[4,"",false],[5,"",false],
    [6,":h-1",false],[6,":h999",false],[6,":h720:h1080",false]]) {
    const item = {...movie,id:"tt9" + ++index}, choice = source(count) + tag;
    f.store.recordProgress(item,43,120,()=>true,choice);
    assert.equal(f.store.cwSource("movie",item.id,item.id),valid ? choice : undefined);
  }
});
