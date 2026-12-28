import { test } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { effectiveAddonRemovals, applyAddonIntents, addonImportAdmission } from "./addonRemovals.ts";

const url = "https://example.invalid/addon/manifest.json";
const fold = (doc) => [...effectiveAddonRemovals(doc)];
test("older reinstall cannot erase newer numeric website removal, including case aliases", () => {
  const doc = { removedAddons: { [url.toUpperCase()]: 500 }, vortx: {
    deletedAddonsTs: { [url]: { removedAt: 100, futureField: "retained" } } } };
  applyAddonIntents(doc, { added: [url] }, 200);
  assert.deepEqual(fold(doc), [url]);
  assert.deepEqual(doc.vortx.deletedAddonsTs[url], { removedAt: 500, addedAt: 200, futureField: "retained" });
});
test("website reinstall publishes addedAt so all surfaces retire an Apple removal", () => {
  const doc = { removedAddons: { [url.toUpperCase()]: 100 }, webAddonRemovals: [url],
    vortx: { deletedAddons: [url], deletedAddonsTs: { [url.toUpperCase()]: { removedAt: 100 } } } };
  applyAddonIntents(doc, { added: [url] }, 200);
  assert.deepEqual(fold(doc), []);
  assert.deepEqual(doc.vortx.deletedAddons, []);
  assert.deepEqual(doc.webAddonRemovals, []);
  assert.deepEqual(doc.vortx.deletedAddonsTs[url], { removedAt: 100, addedAt: 200 });
  applyAddonIntents(doc, { removed: [url] }, 300);
  assert.deepEqual(fold(doc), [url]);
  assert.deepEqual(doc.vortx.deletedAddonsTs[url], { removedAt: 300, addedAt: 200 });
});
test("explicit intents preserve newer peer stamps; absent hints never mutate", () => {
  const doc = { vortx: { deletedAddonsTs: { [url]: { addedAt: 400, removedAt: 100 } } } };
  applyAddonIntents(doc, { removed: [url] }, 300);
  assert.deepEqual(fold(doc), []);
  const snapshot = structuredClone(doc);
  applyAddonIntents(doc, undefined, 900);
  assert.deepEqual(doc, snapshot);
});
test("new Apple reinstall defeats old website and flat removal receipts", () => {
  assert.deepEqual(fold({ removedAddons: { [url]: 100 }, webAddonRemovals: [url],
    vortx: { deletedAddons: [url], deletedAddonsTs: { [url]: { removedAt: 100, addedAt: 200 } } } }), []);
});
test("new website removal still defeats an earlier Apple install", () => {
  assert.deepEqual(fold({ removedAddons: { [url]: 300 }, vortx: {
    deletedAddonsTs: { [url]: { removedAt: 100, addedAt: 200 } } } }), [url]);
});
test("stamp-only removals apply; equal stamps favor the reinstall", () => {
  assert.deepEqual(fold({ vortx: { deletedAddonsTs: { [url]: { removedAt: 300 } } } }), [url]);
  assert.deepEqual(fold({ vortx: { deletedAddonsTs: { [url]: { removedAt: 300, addedAt: 300 } } } }), []);
});
test("legacy removals remain effective without fabricated freshness", () => {
  assert.deepEqual(fold({ webAddonRemovals: [url], vortx: { deletedAddons: [url] } }), [url]);
  assert.deepEqual(fold({ webAddonRemovals: [url], vortx: {
    deletedAddonsTs: { [url]: { addedAt: 2 } } } }), []);
});
test("malformed stamps cannot mask legacy removal and URL identity is normalized", () => {
  assert.deepEqual(fold({ vortx: { deletedAddons: [url.toUpperCase()],
    deletedAddonsTs: { [url]: { removedAt: NaN, addedAt: "200" } } } }), [url]);
  assert.deepEqual(fold({ removedAddons: { [url.toUpperCase()]: 100 }, vortx: {
    deletedAddonsTs: { [` ${url} `]: { addedAt: 200 } } } }), []);
  assert.deepEqual(fold({ removedAddons: [], vortx: null, webAddonRemovals: {} }), []);
});

test("an owner that observed a removal defers an older document-only import without pruning a local add-on", () => {
  const writes = new Map();
  const storage = { getItem: key => writes.get(key) ?? null, setItem: (key, value) => writes.set(key, value) };
  const digest = text => createHash("sha256").update(text).digest("hex");
  const other = "https://other.invalid/manifest.json";
  const admit = (doc, owner = "owner-A") => addonImportAdmission(doc, [url.toUpperCase(), other], owner, digest, storage);
  const receipt = value => ({ vortx: { deletedAddonsTs: { [url]: value } } });
  const removal = receipt({ removedAt: 100 });
  const before = structuredClone(removal);
  assert.deepEqual([...admit(removal).removed], [url]);
  assert.deepEqual(removal, before);
  assert.ok(!JSON.stringify([...writes]).includes("example.invalid"));
  assert.deepEqual([...admit({}).deferred], [url]);
  assert.deepEqual([...admit({}).removed], []);
  assert.deepEqual([...admit({}, "owner-B").deferred], []);
  assert.deepEqual([...admit(receipt({ addedAt: 90 })).deferred], [url]);
  assert.deepEqual([...admit(receipt({ addedAt: 110 })).deferred], []);
  assert.deepEqual([...admit({ webAddonRemovals: [url] }).removed], []);
  assert.deepEqual([...admit({}).deferred], []);
  assert.deepEqual([...admit(receipt({ removedAt: 120 })).removed], [url]);
  assert.deepEqual([...admit({}).deferred], [url]);
  assert.deepEqual([...admit(receipt({ removedAt: 150, addedAt: 150 })).deferred], []);
});

test("unavailable browser persistence and guest reads keep ordinary removal handling", () => {
  const failing = { getItem() { throw new Error("disabled"); }, setItem() { throw new Error("disabled"); } };
  const doc = { webAddonRemovals: [url] };
  for (const owner of [undefined, "owner"]) {
    const state = addonImportAdmission(doc, [url], owner, value => createHash("sha256").update(value).digest("hex"), failing);
    assert.deepEqual([...state.removed], [url]);
    assert.deepEqual([...state.deferred], []);
  }
});

test("saturated compact history never invents removals or loses a newer explicit reinstall", () => {
  const writes = new Map();
  const storage = { getItem: key => writes.get(key) ?? null, setItem: (key, value) => writes.set(key, value) };
  const digest = text => createHash("sha256").update(text).digest("hex");
  const other = "https://only-added.invalid/manifest.json";
  const admit = doc => addonImportAdmission(doc, [other, url], "owner-A", digest, storage);
  const rows = { [url]: { removedAt: 100 }, [other]: { addedAt: 100 } };
  for (let n = 0; n < 10_000; n++) rows["https://bulk.invalid/" + n] = { addedAt: 300 };
  admit({ vortx: { deletedAddonsTs: rows } });
  assert.deepEqual([...admit({}).deferred], [url]);
  const flat = admit({ webAddonRemovals: [other, url] });
  assert.deepEqual([...flat.removed], []);
  assert.deepEqual([...flat.deferred], [url]);
  admit({ vortx: { deletedAddonsTs: { [url]: { addedAt: 110 } } } });
  assert.deepEqual([...admit({}).deferred], []);
});

test("an explicit equal install wins an exact removal even on a separate pull", () => {
  const writes = new Map();
  const storage = { getItem: key => writes.get(key) ?? null, setItem: (key, value) => writes.set(key, value) };
  const digest = text => createHash("sha256").update(text).digest("hex");
  const admit = value => addonImportAdmission({ vortx: { deletedAddonsTs: { [url]: value } } }, [url], "owner-A", digest, storage);
  assert.deepEqual([...admit({ removedAt: 100 }).removed], [url]);
  assert.deepEqual([...admit({}).deferred], [url]);
  assert.deepEqual([...admit({ addedAt: 100 }).deferred], []);
  assert.deepEqual([...admit({ removedAt: 100 }).removed], []);
  assert.deepEqual([...admit({}).deferred], []);
});

test("a shared bucket retains the newer install clock independently of a removal for a different URL", () => {
  const writes = new Map();
  const storage = { getItem: key => writes.get(key) ?? null, setItem: (key, value) => writes.set(key, value) };
  const peer = "https://other.invalid/manifest.json";
  const digest = text => text === JSON.stringify(["owner-A", url]) ? "abc" + "0".repeat(61) :
    text === JSON.stringify(["owner-A", peer]) ? "abc" + "1".repeat(61) : createHash("sha256").update(text).digest("hex");
  const admit = rows => addonImportAdmission({ vortx: { deletedAddonsTs: rows } }, [url, peer], "owner-A", digest, storage);
  const rows = { [url]: { addedAt: 250 }, [peer]: { removedAt: 100 } };
  for (let n = 0; n < 10_000; n++) rows["https://bulk.invalid/" + n] = { addedAt: 300 };
  admit(rows);
  assert.deepEqual([...admit({ [url]: { removedAt: 150 } }).removed], []);
  assert.ok(admit({ [url]: { addedAt: 250 } }).deferred.has(url));
  assert.ok(!admit({ [url]: { addedAt: 251 } }).deferred.has(url));
  assert.ok(admit({}).deferred.has(peer));
});
