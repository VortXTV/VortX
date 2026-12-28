import test, { beforeEach } from "node:test";
import assert from "node:assert/strict";
import { Storage, deferred, seedOwned, session, storageEvent } from "./auth-adoption.fixtures.mjs";

const provider = path => ({ transportUrl: "https://meta.invalid/" + path + "/manifest.json",
  manifest: { id: "same", name: "Same", version: "1", resources: ["meta"] } });
const a = provider("one"), b = provider("two"), c = provider("three");
const type = "series", id = "tt7";
const meta = { type, id, name: "Show", videos: [{ id: "ep", streams: [{ name: "Original" }] }] };
const active = "vortx.web.activeProfile.v1", installed = "vortx.web.addons.v1";
globalThis.window = new EventTarget();
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
localStorage.values.set("vortx.web.profiles.v1", JSON.stringify([{id:"one", name:"A"}, {id:"two", name:"B"}]));
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const { fetchMeta } = await import("./addon.ts");
const { captureMetadataScope } = await import("./addonOrder.ts");
const open = (list = [a], options = {}, kind = type, key = id) => fetchMeta(list, kind, key, {
  current: () => true, owner: captureMetadataScope(), ...options,
});
let calls, hold, reply, respectAbort;
beforeEach(() => {
  calls = [];
  hold = deferred();
  respectAbort = false;
  reply = () => Response.json({ meta });
  localStorage.values.set(active, "one");
  localStorage.values.set(installed, JSON.stringify([a,b,c].map(row => row.transportUrl)));
  globalThis.fetch = async (url, { signal }) => {
    calls.push({ url, signal });
    if (respectAbort) await Promise.race([hold.promise, new Promise((_,reject) => {
      signal.addEventListener("abort", () => reject(new Error("cancelled")), { once:true });
    })]);
    else await hold.promise;
    return reply(url);
  };
});

test("shared metadata counts decoded bytes, cancels an oversized stream and keeps fallback local", async () => {
  const limit = 8 * 1024 * 1024;
  const exact = new Uint8Array(limit).fill(32);
  exact.set(new TextEncoder().encode(JSON.stringify({ meta: { ...meta, name: "Café" } })));
  let cancelled = 0, pulls = 0;
  reply = url => {
    if (!url.includes("/one/")) return Response.json({ meta });
    return new Response(new ReadableStream({
      pull(stream) {
        if (++pulls === 1) stream.enqueue(exact);
        else if (pulls === 2) stream.enqueue(Uint8Array.of(32));
        else stream.close();
      },
      cancel() { cancelled++; },
    }, { highWaterMark: 0 }), { headers: { "content-length": "64", "content-encoding": "gzip" } });
  };
  const reads = [open([a,b]), open([a])];
  hold.resolve();
  assert.deepEqual((await Promise.all(reads)).map(row => row?.name), ["Show", undefined]);
  assert.equal(cancelled, 1);
  assert.equal(pulls, 2);
  assert.equal(calls.length, 2);
  reply = () => new Response(exact);
  assert.equal((await open()).name, "Café");
});

test("the last detail subscriber cancels a pending body read even if fetch ignores abort", async t => {
  const started = deferred(), left = new AbortController(), right = new AbortController();
  let cancelled = 0, body;
  reply = () => new Response(new ReadableStream({
    pull(stream) { body = stream; started.resolve(); },
    cancel() { cancelled++; },
  }, { highWaterMark: 0 }));
  t.after(() => { if (!cancelled) body?.close(); });
  const reads = [left, right].map(view => open([a,b], { signal: view.signal }));
  hold.resolve();
  await started.promise;
  left.abort();
  assert.equal(await reads[0], null);
  assert.equal(cancelled, 0);
  right.abort();
  assert.equal(await reads[1], null);
  assert.equal(cancelled, 1);
  assert.equal(calls.length, 1);
});

test("direct metadata never falls back to an unbounded whole-body API", async () => {
  let whole = 0;
  reply = () => ({ ok: true, status: 200, headers: new Headers(), body: null,
    json: async () => { whole++; return { meta }; },
    arrayBuffer: async () => { whole++; return new ArrayBuffer(0); },
  });
  hold.resolve();
  assert.equal(await fetchMeta([a], type, id), null);
  assert.equal(whole, 0);
});

test("ten simultaneous reads share only transport, including nested JSON isolation, then retry fresh", async () => {
  const reads = Array.from({length:10}, () => open());
  hold.resolve();
  const rows = await Promise.all(reads);
  assert.equal(calls.length, 1);
  rows[0].videos[0].streams[0].name = "Changed";
  assert.equal(rows[1].videos[0].streams[0].name, "Original");
  assert.equal((await open()).name,"Show");
  assert.equal(calls.length, 2);
  assert.deepEqual(localStorage.writes, []);
});

test("similar installation names, revisions, types and IDs never alias", async () => {
  const revised = {...a, manifest: {...a.manifest, version:"2"}};
  const reads = [open(), open([b]), open([revised]), open([a], {}, "movie"), open([a], {}, type, "tt8")];
  hold.resolve();
  const rows = await Promise.all(reads);
  assert.equal(calls.length, 5);
  assert.deepEqual(rows.slice(3), [null,null]);
});

test("a change in the browser's language preferences requires its own provider response", async () => {
  const original = Object.getOwnPropertyDescriptor(navigator, "languages");
  try {
    Object.defineProperty(navigator, "languages", { configurable:true, value:["en"] });
    const one = open();
    Object.defineProperty(navigator, "languages", { configurable:true, value:["fr"] });
    const two = open();
    hold.resolve();
    await Promise.all([one, two]);
    assert.equal(calls.length,2);
  } finally {
    if (original) Object.defineProperty(navigator,"languages",original);
    else delete navigator.languages;
  }
});

test("removing an installation while its response is pending blocks delivery and a late fallback", async () => {
  const old = open([a,b]);
  localStorage.values.set(installed, JSON.stringify([b.transportUrl]));
  const removed = open();
  hold.resolve();
  assert.deepEqual(await Promise.all([old,removed]),[null,null]);
  assert.equal(calls.length,1);
});

test("each caller retains its own ordered fallback and remaining episode providers after a shared error", async () => {
  reply = url => {
    if (url.includes("/one/")) throw Error("offline");
    return Response.json({meta});
  };
  const tails = [];
  const reads = [[a,b,c],[a,c,b]].map((list,i) => open(list, {remaining: rest => { tails[i] = rest; }}));
  hold.resolve();
  assert.deepEqual((await Promise.all(reads)).map(row => row.name),["Show","Show"]);
  assert.deepEqual(tails,[[c],[b]]);
  assert.equal(calls.length,3);
  reply = () => Response.json({meta});
  assert.equal((await open()).name,"Show");
  assert.equal(calls.length,4);
});

for (const invalid of [{ id: "wrong" }, { type: "movie" }, { name: "  " }]) {
  test("invalid shared metadata keeps each caller's fallback order for " + Object.keys(invalid)[0], async () => {
    reply = url => Response.json({ meta: url.includes("/one/") ? { ...meta, ...invalid } : meta });
    const tails = [];
    const reads = [[a,b,c],[a,c,b]].map((list,i) => open(list, { remaining: rest => { tails[i] = rest; } }));
    hold.resolve();
    const resolved = (await Promise.all(reads)).map(({ id, type, name, videos }) => ({ id, type, name, videos }));
    assert.deepEqual(resolved, [meta, meta]);
    assert.deepEqual(tails, [[c],[b]]);
    assert.equal(calls.length, 3);
  });
}

test("a cancelled subscriber cannot abort its peer, trigger a fallback or receive metadata", async () => {
  const controller = new AbortController();
  const first = open([a,b], {signal: controller.signal}), second = open();
  controller.abort();
  hold.resolve();
  assert.equal(await first,null);
  assert.equal((await second).name,"Show");
  assert.equal(calls.length,1);
  assert.equal(calls[0].signal.aborted,false);
});

test("last departure aborts the old request and cannot evict a fresh retry", async () => {
  const controller = new AbortController();
  const old = hold;
  const first = open([a,b], {signal: controller.signal});
  controller.abort();
  await new Promise(resolve => setImmediate(resolve));
  hold = deferred();
  const retry = open();
  old.resolve();
  await new Promise(resolve => setImmediate(resolve));
  const peer = open();
  hold.resolve();
  assert.equal(await first,null);
  assert.equal((await retry).name,"Show");
  assert.equal((await peer).name,"Show");
  assert.equal(calls.length,2);
  assert.equal(calls[0].signal.aborted,true);
  assert.equal(calls[1].signal.aborted,false);
});

for (const [label, key, different, provider] of [
  ["another viewer", active, "two", a],
  ["another viewer reading a different provider", active, "two", c],
  ["a different grant", installed, JSON.stringify([c.transportUrl]), c],
]) {
  for (const abort of [false,true]) {
    test(label + " retires every subscriber before storage events, provider " + (abort ? "honours" : "ignores") + " abort", async () => {
      respectAbort = abort;
      const original = localStorage.getItem(key);
      const first = open([a,b]), peer = open([a,b]);
      localStorage.values.set(key,different);
      const other = open([provider]);
      localStorage.values.set(key,original);
      const retry = open();
      hold.resolve();
      const results = await Promise.all([first, peer, other, retry]);
      assert.deepEqual(results.map(Boolean),[false,false,false,true]);
      assert.equal(calls.length,3);
      assert.ok(calls.every(call => !call.url.includes("/two/")), "retired subscribers must not query a fallback");
    });
  }
}

test("an account change observed before its storage event retires peers across titles", async () => {
  const reads = [open([a,b]), open([a,b])];
  seedOwned(session("pending"));
  const other = open([c], {}, type, "tt8");
  localStorage.values.delete("vortx.session.v1");
  sessionStorage.values.delete("vortx.dk.v2");
  const retry = open();
  hold.resolve();
  const results = await Promise.all([...reads,other,retry]);
  assert.deepEqual(results.map(Boolean),[false,false,false,true]);
  assert.equal(calls.length,2);
});

test("an unbound caller may not borrow a pending response, and can still cancel its own request", async () => {
  const controller = new AbortController();
  const first = open();
  const isolated = open([a], {owner:undefined,signal:controller.signal});
  controller.abort();
  await new Promise(resolve => setImmediate(resolve));
  hold.resolve();
  assert.equal(await isolated,null);
  assert.equal((await first).name,"Show");
  assert.equal(calls.length,2);
  assert.equal(calls[0].signal.aborted,false);
  assert.equal(calls[1].signal.aborted,true);
});

for (const [change, retire] of Object.entries({
  "profile": () => localStorage.values.set(active, "two"),
  "installation replacement at the same URL": () => window.dispatchEvent(new Event("vortx:addons-changed")),
  "profile switch away and back": () => {
    for (const value of ["two","one"]) {
      localStorage.values.set(active, value);
      window.dispatchEvent(Object.assign(new Event("storage"), {key:active}));
    }
  },
  "account": () => { seedOwned(session("different")); storageEvent(); },
})) {
  test(change + " invalidates pending metadata before delivery or another provider", async () => {
    const old = open([a,b]);
    retire();
    const next = open();
    hold.resolve();
    assert.equal(await old,null);
    assert.equal((await next).name,"Show");
    assert.equal(calls.length,2);
  });
}
