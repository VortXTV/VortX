import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { Storage } from "./auth-adoption.fixtures.mjs";

globalThis.window = new EventTarget();
globalThis.location = { origin: "https://watch.example.org" };
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.document = { documentElement: { classList: { contains: () => false }, dataset:{}, style: { setProperty() {}, removeProperty() {} } } };
const inventory = await import("./offlineInventory.ts");
const { offlineViewer } = await import("./offlineViewer.ts");
const profiles = await import("./profiles.ts");
const store = await import("./store.ts");
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const sample = readFileSync(new URL("./playback-sample.mp4", import.meta.url));
const signal = new AbortController().signal;
const site = location.origin, address = site + "/media/test.mp4";
const local = (data = sample) => new Blob([data], { type: "video/mp4" });
const response = (changes = {}) => ({status: 200, url: address, redirected: false, type: "basic",
  headers: new Headers({ "Content-Type": "video/mp4", "Content-Length": String(sample.length) }),
  blob: async () => local(), ...changes });

test("offline route is independent of a title, source or provider", async () => {
  const router = await import("./router.ts");
  location.hash = "#/offline";
  assert.deepEqual(router.parseRoute(), { name: "offline" });
  assert.equal(router.hashFor({ name: "offline" }), "#/offline");
});

test("save only admits direct public same-origin HTTPS MP4, never a credential or hidden endpoint", () => {
  assert.equal(inventory.publicVideo(address), true);
  for (const url of [address + "?key=secret", address + "#abc", address + "?", site + "/media/../test.mp4",
    site + "/media/foo%2fsecret.mp4", site + "/api/token/secret.mp4", site + "/auth.mp4", site + "/media/key=secret.mp4",
    site + "/media/a.m3u8", site + "/media/a.mpd", site + "/media/a.webm", site + "/media/a.mp4#",
    site + "/media/" + "a".repeat(80) + ".mp4", "https://other.example.org/file.mp4",
    "https://joe:pass@watch.example.org/test.mp4", "http://watch.example.org/test.mp4", "blob:" + site + "/file", "file:///a.mp4"]) {
    assert.equal(inventory.publicVideo(url), false, url);
  }
  assert.equal(inventory.publicVideo(site + "/clips.m4v"), true);
});

test("stored titles discard paths, locators, secrets and markup, preserving ordinary titles", () => {
  assert.equal(inventory.videoTitle("  Night   Ferry · S2 E5  "), "Night Ferry · S2 E5");
  assert.equal(inventory.videoTitle("Basic Instinct"), "Basic Instinct");
  for (const name of ["https://one.invalid/name", "user:pass@host", "file:///synthetic", "magnet:?xt=123",
    "Name ?token=secret", "/storage/media/private", "C:\\users\\sample", "john@example.test", "Bearer secret",
    "Authorization: Basic YTpi", "Basic YTpi", "Basic YTpi · S1 E2", "Cookie: session", "Set-Cookie: session",
    "blob:opaque", "eyJ0eXAiOiJ5In0.eyJtc2ciOiJ0In0.signature", "<script>x</script>", "series.invalid/video", "www.stream.example.org",
    "title\u202Eexample", " ", "a".repeat(200)]) assert.equal(inventory.videoTitle(name), "Offline video", name);
});

test("scan the complete container, rejecting truncated data, encrypted or external tracks and non-video", async () => {
  await inventory.checkMP4(local(), signal);
  const altered = (from, to) => {
    const buffer = Buffer.from(sample), pos = buffer.indexOf(from);
    assert.notEqual(pos, -1); buffer.write(to, pos); return local(buffer);
  };
  for (const bad of [local(sample.subarray(0, -1)), local(sample.subarray(0, 300)), local(Buffer.from("#EXTM3U")),
    altered("avc1", "encv"), altered("avcC", "pssh"), altered("url ", "urn "), altered("vide", "soun"),
    altered("mdat", "moof"), altered("moov", "free"), local(Buffer.concat([sample, Buffer.from("extra")]))]) {
    await assert.rejects(inventory.checkMP4(bad, signal));
  }
  await assert.rejects(inventory.checkMP4(local(), AbortSignal.abort()));
});

test("transfer is foreground, credential-free and exact. Every rejection leaves the player alone", async () => {
  const calls = [];
  globalThis.fetch = async (url, options) => { calls.push({url, options}); return response(); };
  const get = (url = address, live = () => true, abort = signal) => inventory.readPublicVideo(url, live, abort);
  await assert.rejects(get(address + "?auth=bad"));
  await assert.rejects(get(address, () => false));
  await assert.rejects(get(address, () => true, AbortSignal.abort()));
  assert.equal(calls.length, 0);
  assert.equal((await get()).size, sample.length);
  const [{url, options}] = calls;
  assert.equal(url, address);
  for (const [key, value] of Object.entries({credentials:"omit", mode:"same-origin", redirect:"error",
    cache:"no-store", referrerPolicy:"no-referrer", signal})) assert.equal(options[key], value);
  for (const changes of [{status:206}, {type:"opaque"}, {redirected:true}, {url:site + "/other.mp4"},
    {headers:new Headers()}, {headers:new Headers({"content-type":"text/html","content-length":"300"})},
    {headers:new Headers({"content-type":"video/mp4","content-length":"300","content-range":"bytes 0-299/300"})},
    {blob:async () => local(sample.subarray(0, 300))}]) {
    globalThis.fetch = async () => response(changes);
    await assert.rejects(get());
  }
  let current = true;
  globalThis.fetch = async () => response({blob: async () => { current = false; return local(); }});
  await assert.rejects(get(address, () => current));
});

test("capacity failures and denied access never fabricate disk space", async () => {
  Object.defineProperty(navigator, "storage", { configurable:true, value:{ estimate:async () => ({quota:1,usage:0}) } });
  let read = false;
  globalThis.fetch = async () => response({blob: async () => { read = true; return local(); }});
  await assert.rejects(inventory.readPublicVideo(address, () => true, signal));
  assert.equal(read, false);
  navigator.storage.estimate = async () => ({quota:0,usage:2});
  assert.equal(await inventory.freeSpace(), null);
  navigator.storage.estimate = async () => { throw Error("hidden"); };
  assert.equal(await inventory.freeSpace(), null);
  delete navigator.storage;
});

test("the selected viewer, a retired ID and account projection are independent authorities", async () => {
  const owner = profiles.profiles()[0], next = profiles.addProfile("Other", "X");
  const a = offlineViewer();
  assert.ok(a?.current());
  const id = crypto.randomUUID();
  localStorage.setItem(a.key, id);
  profiles.setActiveProfile(owner.id);
  assert.equal(a.current(), false);
  assert.notEqual(offlineViewer()?.key, a.key);
  profiles.setActiveProfile(next.id);
  assert.equal(a.current(), false);
  assert.equal(offlineViewer()?.key, a.key);
  profiles.deleteProfile(next.id);
  assert.equal(localStorage.getItem(a.key), null, "deleting also retires an identically reimported ID");
  const raw = localStorage.getItem("vortx.web.profiles.v1");
  for (const row of [{kids:true},{restricted:true},{pinHash:"x"},{locked:true}]) {
    localStorage.setItem("vortx.web.profiles.v1", JSON.stringify([{ ...owner, ...row }]));
    assert.equal(offlineViewer(), null);
  }
  localStorage.setItem("vortx.web.profiles.v1", raw);
  assert.ok(offlineViewer()?.current());
  store.blockNativeAccountProjection("account.other");
  assert.equal(offlineViewer(), null);
  store.setNativeAccountProjection(null);
  const revoked = offlineViewer();
  assert.ok(revoked?.current());
  const prior = localStorage.getItem;
  localStorage.getItem = () => { throw Error("denied"); };
  assert.equal(revoked.current(), false);
  assert.equal(offlineViewer(), null);
  localStorage.getItem = prior;
  assert.equal(revoked.current(), false);
});

test("a recycled native binding cannot recover a retired viewer's files", () => {
  const scope = "account.example";
  const row = id => ({id, name:id, avatar:"x", binding:"revision-a", restricted:false, look:{}});
  profiles.setNativeProfiles(scope, [row("a"),row("b")]);
  const key = profiles.nativeOfflineKey(profiles.localRecommendationSlot("b"), null);
  localStorage.setItem(key, crypto.randomUUID());
  profiles.setNativeProfiles(scope, [row("a"),row("b")]);
  assert.ok(localStorage.getItem(key));
  profiles.setNativeProfiles(scope, [row("a")]);
  profiles.setNativeProfiles(scope, [row("a"),row("b")]);
  assert.equal(localStorage.getItem(key), null);
  profiles.setNativeProfiles("", null);
});

test("account reset, locked viewers, a missing roster and recycled native IDs revoke offline authority", async () => {
  const { fresh, session, seedOwned } = await import("./auth-adoption.fixtures.mjs");
  async function admit(account, old) {
    const f = await fresh();
    if (old) f.local.values = new Map(old);
    seedOwned(account);
    f.vault.startSessionAuthority();
    const p = await import("./profiles.ts" + f.query), s = await import("./store.ts" + f.query);
    const { offlineViewer } = await import("./offlineViewer.ts" + f.query);
    const scope = "account." + account.account.id;
    const row = { id:"reused", name:"Example", binding:"same", restricted:false, look:{} };
    assert.equal(offlineViewer(), null);
    const project = flags => {
      const current = { ...row, ...flags };
      p.setNativeProfiles(scope, [current]);
      s.setNativeAccountProjection({ scope, profiles:[current] });
    };
    project({});
    const viewer = offlineViewer();
    assert.ok(viewer?.current());
    return { f, project, viewer, offlineViewer };
  }
  const a = await admit(session());
  const marker = crypto.randomUUID();
  a.f.local.setItem(a.viewer.key, marker);
  const first = new Map(a.f.local.values);
  const same = await admit(session(), first);
  assert.equal(same.f.local.getItem(same.viewer.key), marker, "same owner survives restart");
  const reset = await admit(session("synthetic-a", 8), first);
  assert.notEqual(reset.viewer.key, a.viewer.key);
  assert.equal(reset.f.local.getItem(reset.viewer.key), null);
  const other = await admit(session("other"), first);
  assert.notEqual(other.viewer.key, a.viewer.key);
  for (const flags of [{locked:true},{kids:true},{pending:true},{restricted:true}]) {
    other.project(flags);
    assert.equal(other.offlineViewer(), null);
    other.project({});
  }
  assert.equal(other.viewer.current(), false);
});
