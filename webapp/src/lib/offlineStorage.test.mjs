import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import test, { afterEach } from "node:test";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

registerHooks({ resolve(specifier, context, next) {
  if (specifier === "./desktop" || specifier === "./offlineStorage" || specifier === "./releaseHeights")
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
}});
const { currentOfflineHost, offlineDecision, refreshOfflineStatus } = await import("./offlineStorage.ts");
const { localFileSlot } = await import("./offlineFileSlot.ts");
globalThis.document = createFakeDom().document;
globalThis.location = { origin: "https://web.vortx.tv" };
const forbidden = [];
const rejectCall = what => () => { forbidden.push(what); throw Error(what); };
globalThis.fetch = rejectCall("network");
function installStorage(storage) {
  Object.defineProperty(navigator, "storage", { configurable: true, value: {
    persist: rejectCall("permission"), getDirectory: rejectCall("open-directory"), ...storage,
  }});
}
const installed = { persisted: async () => true, estimate: async () => ({ quota: 15_000_000, usage: 5_000_000 }) };
afterEach(() => {
  assert.deepEqual(forbidden, []);
  delete globalThis.__TAURI__;
  delete navigator.storage;
  document.documentElement.classList.remove("tv");
});

test("real browser quota, TV wrapper and desktop playback all leave downloads unavailable", async () => {
  installStorage(installed);
  const node = document.createElement("span");
  document.body.appendChild(node);
  const browser = await refreshOfflineStatus(node);
  assert.equal(browser.platform, "browser");
  assert.equal(browser.storage, "persistent");
  assert.equal(browser.availableBytes, 10_000_000);
  assert.match(node.textContent, /10 MB/);
  assert.match(node.textContent, /estimated/i);
  assert.equal(offlineDecision(browser, {operation:"save", bytes:4}).action, "refuse");
  installStorage({ persisted: rejectCall("quota"), estimate: rejectCall("quota") });
  document.documentElement.classList.add("tv");
  assert.equal((await refreshOfflineStatus(node)).platform, "tv");
  assert.match(node.textContent, /TV/);
  document.documentElement.classList.remove("tv");
  globalThis.__TAURI__ = { core: { invoke: rejectCall("shell") } };
  assert.equal((await refreshOfflineStatus(node)).platform, "desktop");
  assert.match(node.textContent, /desktop/i);
  delete globalThis.__TAURI__;
  assert.equal(currentOfflineHost().platform, "browser");
});

test("denied, temporary, unavailable and inconsistent estimates never show invented space", async () => {
  const node = document.createElement("span");
  document.body.appendChild(node);
  for (const [storage, expected] of [
    [{}, "unknown"],
    [{...installed, persisted:async () => false}, "temporary"],
    [{...installed, persisted:async () => { throw new Error("private"); }}, "denied"],
    [{...installed, estimate:async () => { throw new Error("private"); }}, "denied"],
    [{...installed, estimate:async () => ({usage:7,quota:3})}, "persistent"],
    [{...installed, estimate:async () => ({usage:0,quota:Infinity})}, "persistent"],
  ]) {
    installStorage(storage);
    const report = await refreshOfflineStatus(node);
    assert.equal(report.storage, expected);
    if (storage.estimate !== installed.estimate) assert.equal(report.availableBytes, null);
    assert.doesNotMatch(node.textContent, /NaN|Infinity|private|undefined/);
    assert.equal(offlineDecision(report, { operation:"save", bytes:1 }).action, "refuse");
  }
});

test("a replaced Settings panel or desktop takeover cannot publish a stale browser estimate", async () => {
  const node = document.createElement("span");
  document.body.appendChild(node);
  let release;
  installStorage({ ...installed, estimate: () => new Promise(resolve => { release = resolve; }) });
  const late = refreshOfflineStatus(node);
  await Promise.resolve();
  globalThis.__TAURI__ = { core: { invoke: rejectCall("shell") } };
  release({quota:500_000_000, usage:0});
  assert.equal((await late).platform, "desktop");
  assert.doesNotMatch(node.textContent, /500/);
  delete globalThis.__TAURI__;
  const retired = refreshOfflineStatus(node);
  await Promise.resolve();
  node.remove();
  const before = node.textContent;
  release({quota:500_000_000, usage:0});
  await retired;
  assert.equal(node.textContent, before);
});

// No file, URL or real service. Only an explicit foreground grant and a private, in-memory slot.
function fixture() {
  let report = { ...currentOfflineHost(), storage:"persistent", availableBytes:16,
    lifetime:"foreground", reader:"local", owner:"isolated", media:"clear-file" };
  let generation = 1, permitted = true, visible = true, slot = crypto.randomUUID();
  // SHA-256 of exactly the four authorised fixture bytes below.
  const digest = "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a";
  let onWrite = () => {};
  const data = new Map(), calls = [];
  const scope = () => ({ report, generation, permitted, visible, slot, digest });
  const directory = {
    async getFileHandle(id, options) {
      calls.push(options?.create ? "write" : "read");
      if (!options?.create && !data.has(id)) throw new Error("evicted");
      return {
        async createWritable() {
          let bytes;
          return {
            async write(file) { bytes = await file.arrayBuffer(); onWrite(); },
            async close() { calls.push("close"); data.set(id, bytes); },
            async abort() { calls.push("abort"); },
          };
        },
        async getFile() { return new Blob([data.get(id)]); },
      };
    },
    async removeEntry(id) { calls.push("clear"); data.delete(id); },
  };
  return { open: () => localFileSlot(directory, scope), data, calls, scope,
    onWrite: callback => { onWrite = callback; },
    set: change => { report = { ...report, ...change }; },
    switchViewer: () => { slot = crypto.randomUUID(); }, next: () => generation++, deny: () => { permitted = false; }, hide: () => { visible = false; } };
}
const bytes = new Blob([Uint8Array.of(1, 2, 3, 4)]);

test("only the explicit private clear-file fixture qualifies, never a TV or desktop vector", async () => {
  for (const patch of [
    { version:2 }, { platform:"desktop" }, { platform:"tv" }, { platform:"unknown" },
    { storage:"unknown" }, { storage:"temporary" }, { storage:"denied" }, {storage:"evicted"},
    { availableBytes:3 }, { availableBytes:null }, { availableBytes:Infinity }, { availableBytes:1.25 },
    { lifetime:"none" }, { reader:"none" }, { owner:"none" }, { media:"protected" }, { media:"server" },
  ]) {
    const f = fixture();
    f.set(patch);
    assert.equal(await f.open().save(bytes), null, JSON.stringify(patch));
    assert.deepEqual(f.calls, []);
  }
  for (const retire of ["deny","hide","next"]) {
    const f = fixture();
    const queued = f.open().save(bytes);
    f[retire]();
    assert.equal(await queued, null);
    assert.equal(f.data.size, 0);
  }
});

test("ten new fixture instances reopen one opaque handle, without fetching or starting background work", async () => {
  const f = fixture();
  const receipt = await f.open().save(bytes);
  assert.ok(receipt);
  assert.match(receipt.handle, /^[a-f\d-]{36}$/);
  f.set({availableBytes:0});
  for (let i=0; i<10; i++) {
    const copy = await f.open().read(structuredClone(receipt));
    assert.deepEqual(new Uint8Array(await copy.arrayBuffer()), Uint8Array.of(1,2,3,4));
  }
  assert.equal(f.calls.filter(x => x === "read").length >= 10, true);
  assert.equal(await f.open().clear(receipt), true);
  assert.equal(await f.open().read(receipt), null);
  assert.equal(f.data.size, 0);
});

test("an owner change, withdrawn grant, eviction, same-size replacement or malformed handle cannot mount", async () => {
  for (const failure of ["next","deny","hide","evict","replace","path"]) {
    const f = fixture();
    const receipt = await f.open().save(bytes);
    assert.ok(receipt);
    const before = f.calls.length;
    if (failure === "evict") f.data.clear();
    else if (failure === "replace") f.data.set(receipt.handle, new Uint8Array(4).buffer);
    else if (failure === "path") receipt.handle = "../unrelated";
    else f[failure]();
    assert.equal(await f.open().read(receipt), null, failure);
    if (failure !== "evict" && failure !== "replace") {
      assert.equal(await f.open().clear(receipt), false, failure);
      assert.equal(f.calls.length, before, failure);
    }
  }
});

test("the grant is bound to the exact bytes and profile slot, including equal generation numbers", async () => {
  const f = fixture();
  assert.equal(await f.open().save(new Blob([Uint8Array.of(4,3,2,1)])), null);
  assert.equal(f.calls.length, 0);
  const receipt = await f.open().save(bytes);
  f.switchViewer();
  const before = f.calls.length;
  assert.equal(await f.open().read(receipt), null);
  assert.equal(await f.open().clear(receipt), false);
  assert.equal(f.calls.length, before);
});

test("a receipt change during a clear cannot redirect removal", async () => {
  const f = fixture();
  const receipt = await f.open().save(bytes);
  const other = crypto.randomUUID();
  f.data.set(other, await bytes.arrayBuffer());
  const clear = f.open().clear(receipt);
  receipt.handle = other;
  await clear;
  assert.ok(f.data.has(other));
});

test("revocation while staging aborts the writer before close", async () => {
  for (const retire of [f => f.set({ storage:"denied" }), f => f.next(), f => f.switchViewer(), f => f.hide(), f => f.deny()]) {
    const f = fixture();
    f.onWrite(() => retire(f));
    assert.equal(await f.open().save(bytes), null);
    assert.deepEqual(f.calls, ["write", "abort"]);
    assert.equal(f.data.size, 0);
  }
});
