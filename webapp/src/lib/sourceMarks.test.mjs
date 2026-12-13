import test from "node:test";
import assert from "node:assert/strict";
import { fresh, session, seedOwned } from "./auth-adoption.fixtures.mjs";

const active = "vortx.web.activeProfile.v1", roster = "vortx.web.profiles.v1";
const people = [{id:"one",name:"Viewer"},{id:"two",name:"Other"}];
const prefix = "vortx.web.source-marks.";
async function fixture(signedIn = false) {
  const f = await fresh();
  f.local.values.set(roster,JSON.stringify(people));
  f.local.values.set(active,"one");
  if (signedIn) seedOwned(session());
  f.vault.startSessionAuthority();
  const { activeProfile } = await import("./profiles.ts" + f.query);
  const { sourceMarks, matchingMarks } = await import("./sourceMarks.ts" + f.query);
  return { ...f, matchingMarks, sourceMarks: () => sourceMarks(activeProfile()) };
}

test("three exact choices only use the named structured field, never a status, free text or pattern", async () => {
  const { sourceMarks, matchingMarks, local } = await fixture();
  const edit = sourceMarks();
  assert.deepEqual(edit.choices(),["off","off","off"]);
  for (const value of ["Verified","Protected","Cached","Playable","Instant per add-on","WEB link","CAM","(.*)","__proto__","<img>","4K ",null,{}]) {
    assert.equal(edit.save(0,value),false);
  }
  for (const index of [-1,3,0.5,"1"]) assert.equal(edit.save(index,"4K"),false);
  assert.equal(local.writes.length,0);
  for (const [i,key] of ["4K","DV","HEVC"].entries()) assert.equal(edit.save(i,key),true);
  const row = Object.freeze({ quality:"4K", pills:["DV"], facts:["HEVC"], showsCached:true, factsLine:"ignored" });
  assert.equal(matchingMarks(edit.choices(),row).length,3);
  assert.deepEqual(matchingMarks(edit.choices(),{ ...row,quality:null,pills:["4K","HEVC"],facts:["DV","HEVC+","4K"],factsLine:"4K DV HEVC" }),[]);
  const key = [...local.values.keys()].find(key => key.startsWith(prefix));
  assert.match(key,/^vortx\.web\.source-marks\.[a-f0-9]{64}$/);
  for (const raw of ['["4K","HEVC","Cached"]','["4K"]','["4K","DV","HEVC","off"]','{"0":"4K"}','x'.repeat(300)]) {
    local.values.set(key,raw);
    assert.equal(sourceMarks(),null);
    assert.equal(edit.save(1,"off"),false);
    assert.equal(local.values.get(key),raw);
  }
});

test("a stale or unreadable source badge editor cannot overwrite another tab or viewer", async () => {
  const { local, sourceMarks } = await fixture();
  const stale = sourceMarks(), edit = sourceMarks();
  assert.ok(edit.save(1,"AV1"));
  assert.equal(stale.save(0,"4K"),false);
  const writes = local.writes.length;
  local.fault = (op,key) => { if (op === "get" && key.startsWith(prefix)) local.values.set(active,"two"); };
  assert.equal(edit.save(0,"4K"),false);
  local.fault = undefined;
  assert.deepEqual(sourceMarks().choices(),["off","off","off"]);
  local.values.set(active,"one");
  assert.equal(edit.choices(),null);
  assert.deepEqual(sourceMarks().choices(),["off","AV1","off"]);
  local.fault = (op,key) => { if (op === "get" && key.startsWith(prefix)) throw Error("blocked"); };
  assert.equal(sourceMarks(),null);
  local.fault = undefined;
  local.values.set(roster,JSON.stringify([{...people[0],kids:true}]));
  assert.equal(sourceMarks(),null);
  assert.equal(local.writes.length,writes);
});

test("source badges never cross an account, locked profile or native binding, including a change during the read", async () => {
  const { local, query, sourceMarks } = await fixture(true);
  const profiles = await import("./profiles.ts" + query);
  const store = await import("./store.ts" + query);
  const scope = "account." + session().account.id;
  function bind(binding, extra = {}) {
    const profile = { ...people[0], binding, look:{}, restricted:false, ...extra };
    profiles.setNativeProfiles(scope,[profile]);
    store.setNativeAccountProjection({scope,profiles:[profile]});
  }
  bind("first");
  const edit = sourceMarks();
  assert.ok(edit.save(2,"HDR10"));
  local.fault = (op,key) => { if (op === "get" && key.startsWith(prefix)) bind("next"); };
  assert.equal(sourceMarks(),null);
  local.fault = undefined;
  assert.deepEqual(sourceMarks().choices(),["off","off","off"]);
  bind("first");
  assert.equal(edit.save(2,"off"),false);
  assert.deepEqual(sourceMarks().choices(),["off","off","HDR10"]);
  for (const extra of [{kids:true},{locked:true},{pending:true}]) {
    bind("first",extra);
    assert.equal(sourceMarks(),null);
  }
  bind("first");
  seedOwned(session("replacement"));
  assert.equal(sourceMarks(),null);
});
