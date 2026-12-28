import assert from "node:assert/strict";
import { test } from "node:test";
import { fresh } from "./auth-adoption.fixtures.mjs";

const disk = () => import("./managedMedia.ts");
const data = [new Uint8Array([1, 2, 3]), new Uint8Array([4, 5])];
const source = (parts = data, bytes = 5) => ({ bytes, count: parts.length, read: async i => parts[i] });
const live = () => true;

test("a complete review reads each byte and distinguishes missing, damaged and unreadable copies", async () => {
  const { inspectMedia } = await disk();
  for (const [parts, length, state, verified] of [
    [data, 5, "Complete", 5], [[undefined, undefined], 5, "Missing", 0],
    [[undefined, data[1]], 5, "Partial", 2], [[data[0], new Uint8Array()], 5, "Partial", 3],
    [data, 6, "Partial", 5], [data, 4, "Partial", 5],
  ]) assert.deepEqual(await inspectMedia(source(parts, length), live), {state, verified});
  await assert.rejects(inspectMedia({...source(), read:async () => { throw Error("storage"); }}, live));
  let calls = 0;
  await assert.rejects(inspectMedia({...source(), read:async i => { calls++; return data[i]; }}, () => !calls));
  assert.equal(calls, 1);
});

test("the destination guard counts actual site space only for the site and respects its separate recording cap", async () => {
  const { siteCapacity } = await disk();
  for (const [quota, usage, limit, expected] of [[10, 4, 8, 6], [10, 4, 3, 3], [10, 10, 8, 0],
    [1, 2, 7, null], [1, -1, 7, null], [undefined, 0, 7, null], [3.2, 1, 2, null]]) {
    const estimate = async () => ({quota, usage});
    assert.equal(await siteCapacity(limit, estimate), expected);
  }
  assert.equal(await siteCapacity(10, async () => { throw Error(); }), null);
});

function fixture({ collision = false, short = false, altered = false, full = false, onWrite = () => {} } = {}) {
  const calls = [];
  let saved = new Uint8Array(), position = 0, closed = false;
  const handle = {
    kind: "file",
    getFile: async () => {
      calls.push("read");
      const bytes = saved.slice();
      if (closed && altered) bytes[0] ^= 1;
      return new Blob([closed && short ? bytes.slice(1) : bytes]);
    },
    async createWritable(options) {
      calls.push("create");
      assert.equal(options.mode, "exclusive");
      return {
        async truncate(size) {
          calls.push("reserve");
          if (full) throw new DOMException("No space", "QuotaExceededError");
          saved = new Uint8Array(size);
        },
        async write(block) { calls.push("write"); saved.set(block, position); position += block.length; onWrite(); },
        async close() { calls.push("close"); closed = true; },
        async abort() { calls.push("abort"); },
      };
    },
  };
  const folder = {
    kind: "directory",
    async getFileHandle(name, options) {
      assert.match(name, /^Recording-[a-f0-9]{32}\.ts$/);
      calls.push(options?.create ? "new" : "probe");
      if (!options?.create && !collision) throw new DOMException("missing", "NotFoundError");
      return {...handle, name};
    },
  };
  return { calls, folder, bytes: () => [...saved] };
}

test("picker copy reserves only the chosen file, checks every byte after close and never erases on failure", async () => {
  const { copyMedia } = await disk();
  let active = true;
  const copy = async (f, input = source()) => copyMedia("ts", () => active, async () => input, () => {}, async options => {
    assert.equal(options.mode, "readwrite");
    return f.folder;
  });
  const ok = fixture();
  await copy(ok);
  assert.deepEqual(ok.bytes(), [1, 2, 3, 4, 5]);
  assert.deepEqual(ok.calls, ["probe", "new", "read", "create", "reserve", "write", "write", "close", "read"]);
  for (const fault of [{ altered:true }, { short:true }, { collision:true }, { full:true }]) {
    const bad = fixture(fault);
    await assert.rejects(copy(bad));
    if (fault.collision) assert.deepEqual(bad.calls, ["probe"]);
    if (fault.full) assert.deepEqual(bad.calls.slice(-2), ["reserve", "abort"]);
  }
  for (const parts of [[data[0]], [undefined, data[1]]]) {
    const f = fixture();
    await assert.rejects(copy(f, source(parts)));
    assert.ok(!f.calls.includes("close"));
  }
  const stopped = fixture({ onWrite: () => { active = false; } });
  await assert.rejects(copy(stopped));
  assert.deepEqual(stopped.calls.slice(-2), ["write", "abort"]);
  const retired = fixture();
  await assert.rejects(copy(retired));
  assert.equal(retired.calls.length, 0);
});

test("only a secure non-TV host with a real system picker offers a verified copy", async () => {
  const { mediaPicker } = await disk();
  const { query } = await fresh();
  assert.ok(query);
  globalThis.isSecureContext = true;
  assert.equal(mediaPicker(), undefined);
  window.showDirectoryPicker = async () => {};
  assert.equal(typeof mediaPicker(), "function");
  document.documentElement.classList.contains = name => name === "tv";
  assert.equal(mediaPicker(), undefined);
  document.documentElement.classList.contains = () => false;
  globalThis.isSecureContext = false;
  assert.equal(mediaPicker(), undefined);
});

test("removed recordings retain the exact index and positions, reject appends, and malformed flags fail closed", async () => {
  const { validShelf, appendRecording, storedBytes } = await import("./liveRecordingStore.ts");
  const capture = {id:"a".repeat(32), station:"station." + "b".repeat(64), target:4, start:Date.now()};
  const shelf = {rules:[],files:[]};
  appendRecording(shelf, capture, 4, 564);
  const file = shelf.files[0];
  file.removed = true;
  assert.ok(validShelf(shelf));
  assert.equal(storedBytes(shelf), 564);
  assert.throws(() => appendRecording(shelf, capture, 4, 564));
  assert.equal(file.bytes, 564);
  for (const bad of [false, "yes", 1, null, undefined]) {
    file.removed = bad;
    assert.equal(validShelf(shelf), false);
  }
  delete file.removed;
  assert.ok(validShelf(shelf));
});
