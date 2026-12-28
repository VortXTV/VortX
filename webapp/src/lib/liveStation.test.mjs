import test from "node:test";
import assert from "node:assert/strict";
import { Storage, fresh, session, seedOwned } from "./auth-adoption.fixtures.mjs";

test("Station memory rechecks storage and ownership, purges by viewer and rejects raw or invalid choices", async () => {
  const { stationMemory } = await import("./liveStation.ts");
  const { localAgendaKey, forgetLiveProfile, purgeAllLiveMemory } = await import("./liveGuide.ts");
  const device = globalThis.localStorage = new Storage();
  const owner = "a".repeat(64), station = "b".repeat(64);
  const key = localAgendaKey("test",undefined,true) + ".stations";
  let active = true;
  const open = (identity = station, stamp = owner) => stationMemory(device,key,stamp,() => active).forStation(identity,() => active);
  const panel = open();
  assert.equal(panel.save({ fit:"cover", language:"fr-ca", delay:200 }), true);
  const previous = device.getItem(key);
  assert.deepEqual(open().read(), { fit:"cover", language:"fr-ca", delay:200 });
  assert.deepEqual(open("c".repeat(64)).read(), {});
  for (const unsafe of [{language:"https://example.invalid"}, {language:"x-private"}, {language:"und"},
      {delay:1.1}, {delay:2050}, {delay:-500}, {fit:"none"}, {title:"Private"}])
    assert.equal(panel.save(unsafe), false);
  assert.equal(device.getItem(key), previous);
  device.setItem(key, "bad");
  assert.equal(panel.save({language:"en"}),false);
  assert.equal(open().read(),undefined);
  device.setItem(key,previous);
  assert.equal(open().save(null),true);
  assert.deepEqual(open().read(),{});
  assert.equal(open().save({fit:"contain"}),true);
  active = false;
  assert.equal(panel.read(),undefined);
  assert.equal(panel.save({language:"en"}),false);
  active = true;
  assert.deepEqual(open(station, "d".repeat(64)).read(), {}, "a reset account cannot inherit settings");
  assert.equal(device.getItem(key),null, "reset removes the old generation from this device");
  assert.equal(open().save({fit:"cover"}),true);
  forgetLiveProfile("test");
  assert.equal(device.getItem(key),null);
  assert.equal(open().save({language:"de"}),true);
  purgeAllLiveMemory();
  assert.equal(device.getItem(key),null);
});

test("Station audio delay reuses one attached source, restores milliseconds and never captures an unsupported video", async t => {
  const { stationDelay } = await import("./stationDelay.ts");
  let available = false, sources = 0, closes = 0;
  const output = {}, video = {}, seconds = {value:0};
  const delay = {delayTime:seconds,connect(target) { assert.equal(target,output); }, disconnect() {}};
  globalThis.window = { AudioContext: class {
    destination = output;
    state = "running";
    createDelay() { return delay; }
    createMediaElementSource(v) {
      assert.equal(v,video); sources++;
      return {connect(node) { assert.equal(node,delay); },disconnect() {}};
    }
    async close() { closes++; }
  }};
  t.after(() => { delete globalThis.window; });
  const controller = stationDelay(video, () => available);
  assert.equal(await controller.apply(200),false);
  assert.equal(sources,0);
  available = true;
  assert.equal(await controller.apply(200),true);
  assert.equal(seconds.value,0.2);
  assert.equal(await controller.apply(350),true);
  assert.equal(seconds.value,0.35);
  assert.equal(sources,1);
  available = false;
  controller.refresh();
  assert.equal(seconds.value,0);
  controller.dispose();
  assert.equal(closes,1);
  assert.equal(await controller.apply(150),false);
});

test("Station audio delay waits for running output and rejects late permission after replacement", async t => {
  const { stationDelay } = await import("./stationDelay.ts");
  let valid = true, captures = 0, closes = 0, resume;
  globalThis.window = { AudioContext: class {
    state = "suspended";
    async resume() { await new Promise(done => { resume = done; }); this.state = "running"; }
    createDelay() { return {delayTime:{}, connect() {}, disconnect() {}}; }
    createMediaElementSource() { captures++; return {connect() {},disconnect() {}}; }
    async close() { closes++; }
  }};
  t.after(() => { delete globalThis.window; });
  const controller = stationDelay({}, () => valid);
  const stale = controller.apply(200);
  assert.equal(captures,0);
  valid = false;
  resume();
  assert.equal(await stale,false);
  assert.equal(captures,0);
  valid = true;
  const pending = controller.apply(150);
  resume();
  assert.equal(await pending,true);
  assert.equal(controller.value(),150);
  controller.dispose();
  assert.equal(captures,1);
  assert.equal(closes,2);
});

test("Station choices survive a matching shared roster and are deleted when the parent binding changes", async () => {
  const { local, vault, query } = await fresh();
  const account = session("synthetic-a", 3);
  seedOwned(account);
  vault.startSessionAuthority();
  const scope = "account." + account.account.id;
  const profiles = await import("./profiles.ts" + query);
  const store = await import("./store.ts" + query);
  const { nativeAgendaKey } = await import("./liveGuide.ts" + query);
  const { stationMemory } = await import("./liveStation.ts" + query);
  const binding = (kind,value) => JSON.stringify({account:{kind,value},revision:0});
  const load = parent => {
    const rows = [{id:"main",name:"Main",main:true,kids:false,binding:binding("own",parent)},
      {id:"viewer",name:"Viewer",kids:false,binding:binding("shared","main")}];
    store.setNativeAccountProjection({scope,profiles:rows});
    profiles.setNativeProfiles(scope, rows.map(row => ({...row, look:{}, restricted:false})));
    local.setItem("vortx.web.activeProfile.v1." + scope,"viewer");
    window.dispatchEvent(new Event("vortx:profile-changed"));
  };
  load("first");
  const slot = profiles.localRecommendationSlot("viewer");
  assert.ok(slot);
  const key = nativeAgendaKey(slot) + ".stations";
  const row = stationMemory(local,key,"a".repeat(64),() => true).forStation("b".repeat(64),() => true);
  assert.equal(row.save({fit:"contain"}),true);
  load("first");
  assert.ok(local.getItem(key));
  load("other");
  assert.equal(local.getItem(key),null);
  assert.equal(row.save({fit:"fill"}),false);
});
