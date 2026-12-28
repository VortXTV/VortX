import assert from "node:assert/strict";
import { test } from "node:test";
import { fresh, deferred } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, keydown } from "./fixtures/fakeDom.mjs";

const flush = () => new Promise(resolve => setImmediate(resolve));
const file = (key, durationMs, bytes, positionMs = 0) => ({key, label:key, durationMs, bytes, positionMs});
const time = (cap, options) => ({unit:"time", cap, ...options});

test("sum exact times before rounding, retain separate unknowns, and count a verified file only once", async () => {
  const {tripPlan, tripTime} = await import("./tripQueue.ts");
  const files = [file("first", 90200, 800, 60000), file("second", 29800, 200),
    file("first", 60_000, 300), file("third", null, 37), file("other", 1, null)];
  const result = tripPlan(files, time(60_000));
  assert.deepEqual(result.rows.map(r => r.reason), ["fits", "fits", "unknown", "over"]);
  assert.deepEqual(result.selected, {count:2, durationMs:120_000, remainingMs:60_000, bytes:1_000, unknownTime:0, unknownSize:0});
  assert.deepEqual(result.total, {count:4, durationMs:120_001, remainingMs:60_001, bytes:1_037, unknownTime:1, unknownSize:1});
  assert.equal(tripTime(result.selected.remainingMs), "1 min");
  assert.equal(tripTime(3_600_001), "1 h 1 min");
  const packed = tripPlan(files, {unit:"size", cap:1_037});
  assert.deepEqual(packed.rows.map(row => row.reason), ["fits","fits","fits","unknown"]);
  assert.equal(packed.selected.unknownTime, 1);
});

test("budgets cannot use zero, impossible offsets, overflow, or invalid size as proof", async () => {
  const {tripPlan} = await import("./tripQueue.ts");
  for (const wrong of [null, -1, 0, NaN, Infinity, "50", 4.25, Number.MAX_SAFE_INTEGER + 1]) {
    const rows = [file("bad", wrong, wrong)];
    assert.equal(tripPlan(rows, time(90_000)).selected.count, 0);
    assert.equal(tripPlan(rows, {unit:"size",cap:900}).selected.count, 0);
    assert.equal(tripPlan([file("ok",1,1)], time(wrong)).selected.count, 0);
  }
  for (const offset of [-1, "1", NaN, Infinity, 10, 11]) {
    assert.equal(tripPlan([file("bad", 10, 1, offset)], time(10)).selected.count,0);
  }
  const large = tripPlan([file("full", 20, Number.MAX_SAFE_INTEGER),file("extra", 1, 1)],
    {unit:"size",cap:Number.MAX_SAFE_INTEGER});
  assert.equal(large.selected.count,1);
  assert.equal(large.total.unknownSize,1);
});

test("reviews respect the chosen next N before packing, and a skipped row releases its place", async () => {
  const {tripPlan} = await import("./tripQueue.ts");
  const files=[file("one", 20, 1), file("two", 21, 1), file("three", 10, 1)];
  assert.deepEqual(tripPlan(files,time(30,{next:2})).rows.map(r => r.reason), ["fits","over","later"]);
  assert.deepEqual(tripPlan(files,time(30,{next:2, skip:new Set(["two"])})).rows.map(r => r.reason),
    ["fits","skipped","fits"]);
  assert.deepEqual(tripPlan(files,time(30)).rows.map(r => r.reason), ["fits","over","fits"]);
});

async function page() {
  const ctx = await fresh();
  globalThis.HTMLElement = class extends EventTarget {};
  globalThis.document = createFakeDom({Base: HTMLElement}).document;
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  const root = document.body.appendChild(document.createElement("section"));
  const find = id => root.querySelector('[data-trip="' + id + '"]');
  const click = id => {const node = find(id); assert.ok(node, id); node.focus(); node.click();};
  const {mountLocalTrip} = await import("../views/tripPlanner.ts" + ctx.query);
  return {...ctx, root, find, click, mountLocalTrip};
}

test("local review verifies on request only, guards failed files, changes budget and returns focus", async () => {
  const {root, find, click, mountLocalTrip, local} = await page();
  const checks=[], opens=[];
  const entries=[file("safe <name>",3_900_000,950_000_000,300_000), file("other",2_400_000,250_000_000),
    file("do not display",300,100)];
  mountLocalTrip(root, {
    current:()=>true, entries,
    verify:async (index,signal)=>{checks.push(index); assert.equal(signal.aborted,false); if(index===2) throw Error("gone");return true;},
    open:index=>opens.push(index),
  });
  assert.deepEqual(checks, []);
  click("toggle"); await flush();
  assert.deepEqual(checks,[0,1,2]);
  assert.match(root.textContent,/1 h 45 min/);
  assert.match(root.textContent,/1 h 40 min/);
  assert.match(root.textContent,/1 unavailable/);
  assert.doesNotMatch(root.textContent,/do not display/);
  assert.equal(root.querySelector("name"),null);
  assert.equal(find("skip-0").getAttribute("aria-pressed"),"true");
  click("skip-0");
  assert.equal(find("skip-0").getAttribute("aria-pressed"),"false");
  assert.equal(document.activeElement,find("skip-0"));
  click("skip-0");
  click("size");
  click("limit-0");
  assert.match(root.textContent,/Over budget/);
  click("open-1");
  assert.deepEqual(opens,[1]);
  find("toggle").dispatchEvent(keydown("Escape"));
  assert.equal(find("toggle").getAttribute("aria-expanded"),"false");
  assert.equal(document.activeElement,find("toggle"));
  assert.equal(local.writes.length,0);
});

test("cancellation, disconnection and owner loss during verification retire all stale actions", async () => {
  for(const event of ["cancel","disconnected","owner"]) {
    const {root, click, mountLocalTrip} = await page();
    let owner=true, calls=0, signal;
    const pending=deferred();
    mountLocalTrip(root, {
      current:()=>owner, entries:[file("private title",90000,500),file("other",80000,50)],
      verify:async (_,s)=>{calls++;signal=s;return pending.promise;}, open:()=>assert.fail("retired"),
    });
    click("toggle");
    if(event==="cancel") {click("toggle");assert.ok(signal.aborted);}
    if(event==="disconnected") root.remove();
    if(event==="owner") owner=false;
    pending.resolve(true);await flush();
    assert.equal(calls,1);
    assert.doesNotMatch(root.textContent,/private title|other/);
  }
});

test("Recordings budgets only authorised retained bytes, handles incomplete files, and rechecks before Play", async t => {
  const ctx=await page();
  const {root,local,query}=ctx;
  globalThis.indexedDB={};
  Object.assign(window,{setInterval:()=>1,clearInterval(){}});
  document.documentElement.classList.add("tv");
  local.setItem("vortx.web.profiles.v1",JSON.stringify([{id:"me",name:"Me",look:{}}]));
  local.setItem("vortx.web.activeProfile.v1","me");
  const {RecordingStore}=await import("./liveRecordingStore.ts"+query);
  const {showRecordings}=await import("../views/liveRecordings.ts"+query);
  const row={id:"a".repeat(32), start:Date.now()-5*60_000, station:"station."+"b".repeat(64), target:25,
    durations:[22,23,22,23],bytes:752};
  const files=[row,{...row,id:"b".repeat(32),bytes:600},{...row,id:"c".repeat(32),station:"other"},
    {...row,id:"d".repeat(32),start:Date.now()-8*86400_000}];
  const read=[];
  t.mock.method(RecordingStore,"open",async()=>({
    list:async()=>({files,rules:[]}),
    read:async(file,i)=>{read.push([file.id[0],i]);return new Uint8Array(188);},close(){},
  }));
  let permitted=true;
  showRecordings(root,()=>true,id=>permitted&&id===row.station?"Visible station":undefined);
  await flush();
  const dialog=document.getElementById("live-recordings");
  const toggle=dialog.querySelector('[data-trip="toggle"]');
  assert.ok(toggle);
  assert.equal(read.length,0);
  toggle.click();await flush();
  const panel=dialog.querySelector(".trip-planner");
  assert.match(panel.textContent,/1 verified on this device/);
  assert.match(panel.textContent,/2 min total/);
  assert.match(panel.textContent,/1 unavailable/);
  assert.ok(read.length>=5 && read.every(([id])=>id==="a" || id==="b"));
  assert.equal(panel.querySelectorAll('[data-trip^="open-"]').length,1);
  let opened=0;
  dialog.querySelector('[data-record="play"]').addEventListener("click",event=>{event.stopPropagation();opened++;});
  panel.querySelector('[data-trip="open-0"]').click();
  assert.equal(opened,1);
  for(const keyCode of [461,10009]) {
    const back=Object.assign(new Event("keydown",{cancelable:true}),{keyCode,key:"BrowserBack"});
    window.dispatchEvent(back);
    assert.ok(back.defaultPrevented);
    assert.equal(panel.querySelector('[data-trip="toggle"]').getAttribute("aria-expanded"),"false");
    assert.equal(document.getElementById("live-recordings"),dialog);
    panel.querySelector('[data-trip="toggle"]').click();await flush();
  }
  permitted=false;
  panel.querySelector('[data-trip="open-0"]').click();
  assert.equal(opened,1);
  dialog.querySelector('[data-record="close"]').click();
  assert.equal(document.getElementById("live-recordings"),null);
});

test("an overflowing full-duration sum cannot release another slot in the remaining-time budget",async()=>{
  const {tripPlan}=await import("./tripQueue.ts");
  const duration=Number.MAX_SAFE_INTEGER;
  const rows=["one","two","three"].map(id=>file(id,duration,10,duration-1));
  assert.ok(tripPlan(rows,time(2)).selected.count<=2);
});

test("a refreshed shelf keeps this visit’s budget and exclusions but requires a fresh check",async()=>{
  const {root,click,mountLocalTrip,find,query}=await page();
  const {tripChoices}=await import("../views/tripPlanner.ts"+query);
  const choices=tripChoices();
  let checks=0;
  const options={current:()=>true,entries:[file("A",60_000,1e9),file("B",20_000,2e9)],
    verify:async()=>{checks++;return true;},open:()=>assert.fail("unexpected playback")};
  const first=mountLocalTrip(root,options,choices);
  click("toggle");await flush();
  click("size");click("limit-5");click("skip-1");
  first.dispose();
  const second=mountLocalTrip(root,options,choices);
  assert.equal(checks,2);
  assert.equal(find("toggle").getAttribute("aria-expanded"),"false");
  click("toggle");await flush();
  assert.equal(checks,4);
  assert.equal(find("size").getAttribute("aria-pressed"),"true");
  assert.equal(find("limit-5").getAttribute("aria-pressed"),"true");
  assert.equal(find("skip-1").getAttribute("aria-pressed"),"false");
  second.dispose();
});
