import test from "node:test";
import assert from "node:assert/strict";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";

const checksOff = { hideUnknownSize: false, hideUnknownAudio: false, guardAutoQuality: false };
const stored = { ...checksOff, guardAutoQuality: true };
const descriptor = "vortx.session.v1";
const activeKey = "vortx.web.activeProfile.v1";
const rosterKey = "vortx.web.profiles.v1";
const roster = [{ id: "viewer", name: "Viewer" }, { id: "other", name: "Other" }];

async function viewer(signedIn = false) {
  const f = await fresh();
  if (signedIn) seedOwned(session());
  f.local.values.set(rosterKey, JSON.stringify(roster));
  f.local.values.set(activeKey, "viewer");
  f.vault.startSessionAuthority();
  const { sourcePreferences: current, sourcePreferenceEditor: open } = await import("./sourcePreferences.ts" + f.query);
  open().toggle("guardAutoQuality");
  assert.deepEqual(current(), stored);
  return { ...f, current, open };
}

for (const change of ["another tab", "replacement session", "orphan tab key", "orphan legacy key",
  "descriptor unavailable", "tab unavailable"]) {
  test("a cached guest loses source checks before a storage event on " + change, async () => {
    const { vault, local, tab, current, open } = await viewer();
    const authority = vault.sessionOwner();
    assert.equal(authority.mode, "guest");
    const editor = open();
    const writes = local.writes.length;
    if (change === "another tab" || change === "replacement session") {
      seedOwned(session("replacement"));
      if (change === "another tab") tab.values.clear();
    }
    if (change === "orphan tab key") tab.values.set("vortx.dk.v2", "unconfirmed");
    if (change === "orphan legacy key") tab.values.set("vortx.dk.v1", "unconfirmed");
    let reads = 0;
    local.fault = (op, key) => {
      if (op !== "get") return;
      if (key.startsWith("vortx.source-checks.")) reads++;
      if (change === "descriptor unavailable" && key === descriptor) throw Error("unavailable");
    };
    if (change === "tab unavailable") tab.fault = () => { throw Error("unavailable"); };
    assert.deepEqual(current(), checksOff);
    assert.equal(open(), null);
    assert.deepEqual(editor.values, checksOff);
    editor.toggle("hideUnknownSize");
    assert.equal(reads, 0, "do not even read the former viewer's filter record");
    assert.deepEqual(vault.sessionOwner(), authority, "guest checks do not publish a vault transition");
    local.fault = tab.fault = undefined;
    local.values.delete(descriptor);
    tab.values.clear();
    editor.toggle("hideUnknownAudio");
    assert.equal(local.writes.slice(writes).filter(([, key]) => key.startsWith("vortx.source-checks.")).length, 0);
    assert.deepEqual(editor.values, checksOff, "a retired editor stays retired");
    assert.deepEqual(open().values, stored, "reopening restores the original choices");
  });
}

test("a failed profile read retires a source editor even when storage recovers before the next click", async () => {
  const { local, current, open } = await viewer();
  const editor = open();
  const writes = local.writes.length;
  local.fault = (op, key) => { if (op === "get" && key === activeKey) throw Error("unavailable"); };
  editor.toggle("guardAutoQuality");
  local.fault = undefined;
  editor.toggle("guardAutoQuality");
  assert.equal(local.writes.length, writes);
  assert.deepEqual(current(), stored);
  open().toggle("guardAutoQuality");
  assert.deepEqual(current(), checksOff);
});

test("a persisted owner must still own both vault records before reading or editing source checks", async () => {
  const { vault, local, tab, current, open } = await viewer(true);
  assert.equal(vault.sessionOwner().mode, "persisted");
  const editor = open();
  tab.values.delete("vortx.dk.v2");
  const writes = local.writes.length;
  assert.deepEqual(current(), checksOff);
  assert.equal(open(), null);
  editor.toggle("guardAutoQuality");
  assert.equal(local.writes.length, writes);
});

test("a sign-in during a source read retires even an idle editor before the storage event", async () => {
  const { local, current, open } = await viewer();
  const editor = open();
  let switched = false;
  local.fault = (op, key) => {
    if (op === "get" && key.startsWith("vortx.source-checks.")) {
      switched = true;
      const { token, account } = session("other");
      local.values.set(descriptor, JSON.stringify({ token, account }));
    }
  };
  assert.deepEqual(current(), checksOff);
  assert.ok(switched);
  local.fault = undefined;
  local.values.delete(descriptor);
  const writes = local.writes.length;
  editor.toggle("hideUnknownAudio");
  assert.equal(local.writes.length, writes, "a fresh check cannot revive an old control");
  assert.deepEqual(open().values, stored);
});

for (const operation of ["read", "editor", "toggle", "first write", "owner change", "new restriction"]) {
  test("a profile change during the source record lookup denies " + operation, async () => {
    const { local, current, open } = await viewer(operation === "toggle");
    const blank = operation === "first write";
    if (blank) local.values.set(activeKey, "other");
    const editor = open();
    const writes = local.writes.length;
    let changed = false;
    local.fault = (op, key) => {
      if (op !== "get" || !key.startsWith("vortx.source-checks.")) return;
      changed = true;
      if (operation === "owner change") local.values.set(rosterKey, JSON.stringify([...roster].reverse()));
      else if (operation === "new restriction") local.values.set(rosterKey, JSON.stringify([{ ...roster[0], kids: true }]));
      else local.values.set(activeKey, blank ? "viewer" : "other");
    };
    if (operation === "read") assert.deepEqual(current(), checksOff);
    else if (operation === "editor") assert.equal(open(), null);
    else editor.toggle("hideUnknownSize");
    assert.ok(changed);
    local.fault = undefined;
    local.values.set(rosterKey, JSON.stringify(roster));
    local.values.set(activeKey, blank ? "other" : "viewer");
    editor.toggle("hideUnknownSize");
    assert.equal(local.writes.length, writes);
    assert.deepEqual(open().values, blank ? checksOff : stored);
  });
}

for (const change of ["another profile read", "active key event", "roster event"]) {
  test("an idle source editor cannot revive after returning to the same profile on " + change, async () => {
    const { local, current, open } = await viewer();
    const editor = open();
    const writes = local.writes.length;
    local.values.set(activeKey, "other");
    if (change === "another profile read") assert.deepEqual(current(), checksOff);
    else window.dispatchEvent(Object.assign(new Event("storage"), { key: change === "roster event" ? rosterKey : activeKey }));
    local.values.set(activeKey, "viewer");
    assert.deepEqual(current(), stored);
    editor.toggle("guardAutoQuality");
    assert.equal(local.writes.length, writes);
    assert.deepEqual(editor.values, checksOff);
  });
}

test("a replacement native binding cannot inherit a read or a control from the same account and profile", async () => {
  const { local, query, current, open } = await viewer(true);
  const profiles = await import("./profiles.ts" + query);
  const store = await import("./store.ts" + query);
  const scope = "account." + session().account.id;
  const select = binding => {
    const profile = { ...roster[0], binding, look: {}, restricted: false };
    store.setNativeAccountProjection({ scope, profiles: [profile] });
    profiles.setNativeProfiles(scope, [profile]);
  };
  select("one");
  open().toggle("guardAutoQuality");
  const editor = open();
  assert.deepEqual(editor.values, stored);
  const writes = local.writes.length;
  local.fault = (op, key) => {
    if (op === "get" && key.startsWith("vortx.source-checks.")) select("two");
  };
  assert.deepEqual(current(), checksOff);
  local.fault = undefined;
  select("one");
  editor.toggle("guardAutoQuality");
  assert.equal(local.writes.length, writes);
  assert.deepEqual(open().values, stored);
});

test("a playback decision never uses default filters after a temporary read failure", async () => {
  const { local, query, open } = await viewer();
  const { captureSourceChecks } = await import("./sourcePreferences.ts" + query);
  const check = captureSourceChecks();
  const writes = local.writes.length;
  assert.equal(check(), true);
  local.fault = (op, key) => {
    if (op === "get" && key.startsWith("vortx.source-checks.")) throw Error("unavailable");
  };
  assert.equal(check(), false);
  const unavailable = captureSourceChecks();
  local.fault = undefined;
  assert.equal(check(), false);
  assert.equal(unavailable(), false);
  assert.equal(local.writes.length, writes);
  const changed = captureSourceChecks();
  open().toggle("guardAutoQuality");
  assert.equal(changed(), false);
});

for (const kind of ["first confirmation", "another profile", "library only", "plain profile", "plain add-ons",
  "unknown custom event", "another viewer", "restricted", "kids", "retired slot", "source change",
  "credential change", "account reset", "blocked storage"]) {
  test("sync revalidates the active viewer and stream installation at dispatch: " + kind, async () => {
    const { local, query, open } = await viewer(true);
    const use = name => import("./" + name + ".ts" + query);
    const { captureSourceChecks } = await use("sourcePreferences");
    const { viewerLocal } = await use("viewerLocal");
    const { addonOrder, captureMetadataScope } = await use("addonOrder");
    const url = "https://media.invalid/first/manifest.json";
    const add = "vortx.web.addons.v1";
    local.values.set(add, JSON.stringify([url]));
    const check = captureSourceChecks(), editor = open(), next = viewerLocal("up-next");
    const order = addonOrder([{ transportUrl: url }], "stream"), metadata = captureMetadataScope();
    const valid = () => [next.current(), check(), editor.values.guardAutoQuality, order.current(), metadata(url)];
    assert.deepEqual(valid(), [true, true, true, true, true]);
    const profile = "vortx:profile-changed", addons = "vortx:addons-changed";
    const send = (type, detail) => window.dispatchEvent(new CustomEvent(type, { detail }));
    const update = fields => local.values.set(rosterKey, JSON.stringify([{ ...roster[0], ...fields },roster[1]]));
    if (kind === "another profile") local.values.set(rosterKey, JSON.stringify([...roster, { id:"third", name:"Third" }]));
    if (kind === "another viewer") local.values.set(activeKey, "other");
    if (kind === "restricted") update({ restricted:true });
    if (kind === "kids") update({ kids:true });
    if (kind === "retired slot") update({ recommendationSlot:"retired" });
    if (kind === "source change") local.values.set(add, JSON.stringify([url.replace("first","second")]));
    if (kind === "credential change") seedOwned({ ...session(), token:"replacement" });
    if (kind === "account reset") seedOwned(session("synthetic-a", 8));
    if (kind === "blocked storage") local.fault = (op, key) => {
      if (op === "get" && key === activeKey) throw Error("unavailable");
    };
    if (kind === "plain profile") window.dispatchEvent(new Event(profile));
    else if (kind === "plain add-ons") window.dispatchEvent(new Event(addons));
    else if (kind === "unknown custom event") send(addons, { unrelated:true });
    else {
      if (kind !== "first confirmation") send(addons, { libraryOnly:kind === "library only" });
      if (kind !== "library only" && kind !== "source change") send(profile, { fromSync:true });
    }
    // Restore the original bytes before using any grant. The wrong intermediate
    // profile, credential or installation must still retire the old controls.
    local.fault = undefined;
    local.values.set(activeKey, "viewer");
    local.values.set(rosterKey, JSON.stringify(roster));
    local.values.set(add, JSON.stringify([url]));
    seedOwned(session());
    const same = ["first confirmation","another profile","library only"].includes(kind);
    const viewerOnly = same || ["source change","plain add-ons","unknown custom event"].includes(kind);
    assert.deepEqual(valid(), [viewerOnly,viewerOnly,viewerOnly,same,same]);
  });
}

for (const variant of ["insert", "reorder", "remove", "replace", "plain change", "round trip"]) {
  test("a local episode keeps only its installed transports after a roster update: " + variant, async () => {
    const { local, query } = await viewer(true);
    const { addonOrder, captureMetadataScope } = await import("./addonOrder.ts" + query);
    const key = "vortx.web.addons.v1";
    const [a,b,c] = ["a","b","c"].map(id => "https://media.invalid/" + id + "/manifest.json");
    const original = [a,b];
    const rows = original.map(transportUrl => ({ transportUrl }));
    const dispatch = urls => {
      local.values.set(key, JSON.stringify(urls));
      const event = "vortx:addons-changed";
      window.dispatchEvent(variant === "plain change" ? new Event(event) :
        new CustomEvent(event, { detail:{ libraryOnly:false } }));
    };
    local.values.set(key, JSON.stringify(original));
    const grant = captureMetadataScope();
    const order = addonOrder(rows, "stream");
    const catalog = addonOrder(rows, "catalog");
    const search = addonOrder(rows, "search");
    assert.ok(grant(a) && order.current() && catalog.current() && search.current());
    const updated = variant === "remove" || variant === "round trip" ? [a] : variant === "replace" ? [b,c] :
      variant === "reorder" ? [b,a] : [a,c,b];
    dispatch(updated);
    if (variant === "round trip") dispatch(original);
    // New observers of the updated roster must not steal the active episode.
    const refreshed = captureMetadataScope();
    const keep = variant === "insert" || variant === "reorder";
    assert.equal(grant(a), keep);
    assert.equal(grant(c), false, "an old grant never grows");
    assert.equal(order.current(), keep);
    assert.deepEqual(order.addons, rows);
    assert.equal(catalog.current(), false);
    assert.equal(search.current(), false);
    assert.equal(order.save([]), false, "stale stream editors cannot save over a new list");
    assert.equal(order.backups.save([], 2), false);
    if (variant === "insert") {
      assert.equal(refreshed(c), true);
      dispatch([c,b]);
      dispatch([a,c,b]);
      assert.ok(!grant(a) && !order.current());
    }
  });
}

for (const action of ["add", "reorder", "remove"]) {
  test("a control refresh between the native library and add-on events keeps the local episode: " + action, async () => {
    const { local, query } = await viewer(true);
    const { addonOrder, captureMetadataScope } = await import("./addonOrder.ts" + query);
    const [a,b,c] = ["a","b","c"].map(id => "https://media.invalid/" + id + "/manifest.json");
    const key = "vortx.web.addons.v1", from = [a,b];
    local.values.set(key, JSON.stringify(from));
    const grant = captureMetadataScope();
    const order = addonOrder(from.map(transportUrl => ({ transportUrl })), "stream");
    assert.ok(order.current() && grant(a));
    const changes = { add:[c,a,b], reorder:[b,a], remove:[b] };
    let observed;
    window.addEventListener("vortx:library-changed", () => { observed = [order.current(), grant(a), grant(c)]; }, { once:true });
    local.values.set(key, JSON.stringify(changes[action]));
    window.dispatchEvent(new Event("vortx:library-changed"));
    window.dispatchEvent(new CustomEvent("vortx:addons-changed", { detail:{ libraryOnly:false } }));
    const keep = action !== "remove";
    assert.deepEqual(observed, [keep,keep,false]);
    assert.deepEqual([order.current(), grant(a), grant(c)], [keep,keep,false]);
    assert.equal(order.save([]), false);
  });
}

test("a synced addition that is later removed expires only readers which admitted it", async () => {
  const { local, query } = await viewer(true);
  const { addonOrder, captureMetadataScope } = await import("./addonOrder.ts" + query);
  const [a,b,c] = ["a","b","c"].map(id => "https://media.invalid/" + id + "/manifest.json");
  const install = urls => {
    local.values.set("vortx.web.addons.v1", JSON.stringify(urls));
    window.dispatchEvent(new CustomEvent("vortx:addons-changed", { detail:{ libraryOnly:false } }));
  };
  const streams = urls => addonOrder(urls.map(transportUrl => ({ transportUrl })), "stream");
  install([a,b]);
  const active = streams([a,b]), first = captureMetadataScope();
  assert.ok(active.current() && first(a));
  install([a,b,c]);
  const extra = streams([a,b,c]), second = captureMetadataScope();
  assert.ok(active.current() && first(b) && !first(c) && extra.current() && second(c));
  install([b,a]);
  install([a,b,c]);
  assert.equal(extra.current(), false);
  assert.equal(second(c), false);
  assert.ok(active.current() && first(a));
  assert.equal(active.save([]), false);
  assert.equal(first(c), false);
  const third = captureMetadataScope();
  assert.ok(third(c) && !second(c) && first(b));
  install([a,c]);
  install([a,b,c]);
  assert.ok(!first(b) && !active.current() && !third(c));
});

test("the actual account sender confirms the same viewer, then changes another row and retires a PIN", async () => {
  const { query } = await viewer(true);
  const use = name => import("./" + name + ".ts" + query);
  const account = await use("account");
  account.currentSession();
  const { captureSourceChecks } = await use("sourcePreferences");
  const { viewerLocal } = await use("viewerLocal");
  const { addonOrder } = await use("addonOrder");
  const check = captureSourceChecks(), next = viewerLocal("bad-source-auto-retry"), order = addonOrder([], "stream");
  const valid = () => [next.current(), check(), order.current()];
  const row = (id, main) => ({ id, main, name:id, locked:false, pinHash:"", settings:{ isKids:false } });
  const owner = row("viewer",true);
  const receive = (...profiles) => assert.ok(account.applySyncDoc({vortx:{profiles}}));
  assert.deepEqual(valid(),[true,true,true]);
  receive(owner);
  assert.deepEqual(valid(),[true,true,true]);
  receive(owner, row("third",false));
  assert.deepEqual(valid(),[true,true,true]);
  receive({ ...owner, locked:true, pinHash:"set" });
  receive(owner);
  assert.deepEqual(valid(),[false,false,false]);
});

test("another tab can rename the viewer without losing Next but a lock permanently retires it", async () => {
  const { local, query } = await viewer();
  const { captureSourceChecks } = await import("./sourcePreferences.ts" + query);
  const { viewerLocal } = await import("./viewerLocal.ts" + query);
  const { addonOrder } = await import("./addonOrder.ts" + query);
  const check = captureSourceChecks(), next = viewerLocal("bad-source-auto-retry"), order = addonOrder([], "stream");
  const valid = () => [next.current(), check(), order.current()];
  const publish = fields => {
    const oldValue = local.values.get(rosterKey);
    const newValue = JSON.stringify([{...roster[0], ...fields}, roster[1]]);
    local.values.set(rosterKey, newValue);
    window.dispatchEvent(Object.assign(new Event("storage"), { key:rosterKey, oldValue, newValue }));
  };
  assert.deepEqual(valid(), [true,true,true]);
  publish({ name:"New" });
  assert.deepEqual(valid(), [true,true,true]);
  publish({ name:"New", locked:true });
  publish({});
  assert.deepEqual(valid(), [false,false,false]);
});

for (const change of ["renamed", "locked", "binding", "parental"]) {
  test("a native roster refresh preserves only an unchanged viewer grant: " + change, async () => {
    const { query } = await viewer(true);
    const use = name => import("./" + name + ".ts" + query);
    const { captureSourceChecks } = await use("sourcePreferences");
    const { viewerLocal } = await use("viewerLocal");
    const { addonOrder } = await use("addonOrder");
    const store = await use("store"), profiles = await use("profiles");
    const { recommendationRestricted } = await use("nativeSyncProjection");
    const scope = "account." + session().account.id;
    const owner = { id:"viewer", name:"Viewer", main:true, look:{}, binding:"main", restricted:false, settings:{disabledAddons:[]} };
    const project = fields => {
      const rows = [{...owner,...fields}];
      store.setNativeAccountProjection({ scope, profiles: rows, addonsByProfile:{}, addonOrderByProfile:{} });
      profiles.setNativeProfiles(scope, rows);
      window.dispatchEvent(new CustomEvent("vortx:addons-changed", {detail:{libraryOnly:false}}));
      window.dispatchEvent(new CustomEvent("vortx:profile-changed", {detail:{fromSync:true}}));
    };
    project({});
    const check = captureSourceChecks(), next = viewerLocal("bad-source-auto-retry"), order = addonOrder([], "stream");
    const valid = () => [next.current(), check(), order.current()];
    assert.deepEqual(valid(),[true,true,true]);
    project({ renamed:{name:"New"}, locked:{locked:true,restricted:true}, binding:{binding:"new"},
      parental:{[recommendationRestricted]:true} }[change]);
    project({});
    const same = change === "renamed";
    assert.deepEqual(valid(),[same,same,same]);
  });
}
