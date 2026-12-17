import { admit, Locks } from "./auth-adoption.fixtures.mjs";
import { test } from "node:test";
import assert from "node:assert/strict";

const local = new Map();
const sessionStorageValues = new Map();
const storage = (values) => ({
  getItem: (key) => (values.has(key) ? values.get(key) : null),
  setItem: (key, value) => values.set(key, String(value)),
  removeItem: (key) => values.delete(key),
  clear: () => values.clear(),
});
globalThis.localStorage = storage(local);
globalThis.sessionStorage = storage(sessionStorageValues);
globalThis.document = { documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } } };
globalThis.window = new EventTarget();
globalThis.matchMedia = () => ({ matches: false });
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { onLine: true, locks: new Locks() } });

local.set("vortx.web.profiles.v1", JSON.stringify([{ id: "owner", name: "Owner", main: true }]));
local.set("vortx.web.activeProfile.v1", "owner");

const vault = await import("./vault.ts");
const { __syncCryptoTestHooks } = vault;
const { sealDocument, openDocument } = __syncCryptoTestHooks;
const account = await import("./account.ts");
const { applySyncDoc, __continueWatchingSyncTestHooks } = account;
const { clearProgress, continueWatching, webProgressTombstones } = await import("./store.ts");

async function installServer(accountSession, initialDoc) {
  let version = 20;
  let document = await sealDocument(
    accountSession.dataKey,
    new TextEncoder().encode(JSON.stringify(initialDoc)),
    accountSession.account.id,
    version,
    false,
  );
  globalThis.fetch = async (_input, init = {}) => {
    if ((init.method ?? "GET") === "PUT") {
      const body = JSON.parse(String(init.body));
      assert.ok(body.version > version);
      version = body.version;
      document = body.document;
      return new Response(JSON.stringify({ accepted: true }), {
        status: 200,
        headers: { "content-type": "application/json" },
      });
    }
    return new Response(JSON.stringify({ document, version }), {
      status: 200,
      headers: { "content-type": "application/json" },
    });
  };
  return async () => {
    const plaintext = await openDocument(accountSession.dataKey, document, accountSession.account.id, version);
    return JSON.parse(new TextDecoder().decode(plaintext));
  };
}

const remoteEntry = (patch = {}) => ({
  id: "imdb:tt0903747",
  type: "series",
  name: "Breaking Bad",
  v: "tt0903747:5:16",
  t: 900,
  d: 2700,
  ...patch,
});

test("account adapter unions removals, preserves foreign fields, and respects no-clock hydration", async () => {
  const accountSession = {
    token: "token-cw",
    account: { id: "acct-cw", email: "owner@example.test", username: "owner" },
    dataKey: crypto.getRandomValues(new Uint8Array(32)),
  };
  const browserBRemoval = { keys: ["id:series:tmdb:999"], removedAt: 500 };
  const initialDoc = {
    foreignAccountField: { keep: true },
    webProgress: {
      foreignProgressField: "keep",
      owner: [remoteEntry()],
      removed: { owner: [browserBRemoval] },
    },
  };
  const readServer = await installServer(accountSession, initialDoc);

  local.set(
    "vortx.web.cw.v1",
    JSON.stringify([{
      id: "imdb:tt0903747",
      type: "series",
      name: "Breaking Bad",
      resumeId: "tt0903747:5:16",
      position: 900,
      duration: 2700,
      updatedAt: 900,
    }]),
  );
  clearProgress("imdb:tt0903747");
  const [browserARemoval] = webProgressTombstones();
  await admit(vault, accountSession, account);
  assert.deepEqual(webProgressTombstones(), [browserARemoval], "owner tombstone uses the account base scope");
  await __continueWatchingSyncTestHooks.pushWebProgress(accountSession);

  const synced = await readServer();
  assert.deepEqual(synced.foreignAccountField, { keep: true });
  assert.equal(synced.webProgress.foreignProgressField, "keep");
  assert.equal(
    synced.webProgress.removed.owner.length,
    2,
    `concurrent browser removals are unioned: ${JSON.stringify(synced.webProgress.removed.owner)}`,
  );

  applySyncDoc(synced);
  assert.deepEqual(continueWatching(), [], "missing remote lastWatched stays older than the local tombstone");

  applySyncDoc({
    webProgress: {
      owner: [remoteEntry({ lastWatched: browserARemoval.removedAt + 1 })],
      removed: synced.webProgress.removed,
    },
  });
  assert.deepEqual(
    continueWatching().map((entry) => entry.id),
    ["imdb:tt0903747"],
    "an explicitly newer rewatch supersedes the tombstone",
  );

  local.set("vortx.web.cw.v1.overlay", JSON.stringify([{
    id: "imdb:tt0903747",
    type: "series",
    name: "Breaking Bad",
    resumeId: "tt0903747:5:16",
    position: 900,
    duration: 2700,
    updatedAt: browserARemoval.removedAt - 1,
  }]));
  applySyncDoc({
    vortx: {
      byProfile: {
        overlay: {
          library: [remoteEntry({ lastWatched: browserARemoval.removedAt - 1 })],
          removed: [browserARemoval],
        },
      },
    },
  });
  assert.deepEqual(
    JSON.parse(local.get("vortx.web.cw.v1.overlay") ?? "[]"),
    [],
    "Apple byProfile removals are folded before web hydration",
  );
});

test("an overlay finish preserves newer rewatches, unknown fields, other viewers and title-only removal channels", async () => {
  await account.signOut();
  const s = {
    token: "synthetic-cw",
    account: { id: "acct-finish", email: "finish@example.test", username: "viewer" },
    dataKey: crypto.getRandomValues(new Uint8Array(32)),
  };
  const store = await import("./store.ts");
  local.delete("vortx.web.cw.removed.v1");
  local.delete("vortx.web.cw.v1");
  store.recordProgress({ ...remoteEntry(), resumeId: "tt0903747:5:16" }, 95, 100);
  const [finish] = webProgressTombstones();
  assert.ok(finish);
  const newer = new Date(finish.removedAt + 5000).toISOString();
  const original = {
    removed: { owner: [{ keys: ["legacy"], removedAt: 1 }], byProfile: { other: [] }, extra: true },
    finished: { owner: [], byProfile: { other: [{ keys: ["foreign"], removedAt: 1 }] }, extra: "keep" },
    owner: [remoteEntry({ lastWatched: finish.removedAt - 1 })],
    byProfile: { other: [remoteEntry()], overlay: [
      remoteEntry({ lastWatched: newer, future: true }),
      remoteEntry({ v: "tt0903747:5:17", lastWatched: finish.removedAt - 1 }),
    ] },
  };
  const readServer = await installServer(s, { webProgress: original });
  await admit(vault, s, account);
  await __continueWatchingSyncTestHooks.pushWebProgress(s, "overlay", {
    entries: [remoteEntry({ lastWatched: finish.removedAt, t: 110 })], tombstones: [finish], revision: 1,
  });
  const { webProgress: result } = await readServer();
  assert.deepEqual(result.removed, original.removed);
  assert.deepEqual(result.owner, original.owner);
  assert.deepEqual(result.byProfile.other, original.byProfile.other);
  assert.deepEqual(result.finished, { ...original.finished, byProfile: { ...original.finished.byProfile, overlay: [finish] } });
  const rewatch = result.byProfile.overlay.find(row => row.v === "tt0903747:5:16");
  assert.equal(rewatch.future, true);
  assert.equal(rewatch.t, 900);
  assert.equal(result.byProfile.overlay.length, 2);
});

test("unknown same-target marker data prevents an overwrite without blocking unrelated scopes", async (t) => {
  const { episodeFinishKeys } = await import("./continue-watching-dedupe.ts");
  const episode = { keys: [...episodeFinishKeys(remoteEntry(), remoteEntry().v)], removedAt: Date.now() };
  const title = { keys: ["series\u001ftt0903747"], removedAt: episode.removedAt };
  for (const [field, previous, incoming] of [
    ["finished", { ...episode, future: { retain: true } }, episode],
    ["removed", { ...title, keys: [...title.keys, ...episode.keys] }, title],
    ["removed", { ...title, keys: [] }, title],
  ]) await t.test(`${field} preserves ${Object.hasOwn(previous, "future") ? "unknown fields" : previous.keys.length ? "mixed keys" : "empty keys"}`, async () => {
    await account.signOut();
    const s = {
      token: "synthetic-markers",
      account: { id: `acct-markers-${field}-${previous.keys.length}`, email: "markers@example.test", username: "viewer" },
      dataKey: crypto.getRandomValues(new Uint8Array(32)),
    };
    const initial = { webProgress: { [field]: { owner: [previous] } } };
    const readServer = await installServer(s, initial);
    await admit(vault, s, account);
    const edit = { entries: [], tombstones: [incoming], revision: 1 };
    await assert.rejects(__continueWatchingSyncTestHooks.pushWebProgress(s, "", edit), /Unrecognized progress markers/);
    assert.deepEqual(await readServer(), initial);
    await __continueWatchingSyncTestHooks.pushWebProgress(s, "other", edit);
    const result = (await readServer()).webProgress[field];
    assert.deepEqual(result.owner, [previous]);
    assert.deepEqual(result.byProfile.other, [incoming]);
  });
});

test("finishing a series retains unrelated legacy rows without v and with string playback times", async () => {
  await account.signOut();
  const s = {
    token: "synthetic-reader",
    account: { id: "acct-reader", email: "reader@example.test", username: "viewer" },
    dataKey: crypto.getRandomValues(new Uint8Array(32)),
  };
  const { episodeFinishKeys } = await import("./continue-watching-dedupe.ts");
  const episode = { keys: [...episodeFinishKeys(remoteEntry(), remoteEntry().v)], removedAt: Date.now() };
  const first = { id: "tt555", type: "movie", name: "Old", t: "20", d: "100", future: ["keep"] };
  const second = { ...first, id: "tt556", v: "tt556", t: "33.5", lastWatched: "2024-02-21T12:34:00Z" };
  const readServer = await installServer(s, { webProgress: { owner: [first, second, remoteEntry()] } });
  await admit(vault, s, account);
  await __continueWatchingSyncTestHooks.pushWebProgress(s, "", { entries: [], tombstones: [episode], revision: 1 });
  const result = await readServer();
  assert.deepEqual(result.webProgress.owner.map(r => [r.id, r.v, r.t, r.d, r.future]), [
    ["tt556", "tt556", 33.5, 100, ["keep"]], ["tt555", "tt555", 20, 100, ["keep"]],
  ]);
  assert.equal(result.webProgress.owner[1].lastWatched, 0, "undated rows never acquire fabricated freshness");
});

test("the watch clock hint follows only the selected, available account binding", async () => {
  const { readFileSync } = await import("node:fs");
  const { projectNativeSync } = await import("./nativeSyncProjection.ts");
  const { setNativeProfiles, setActiveProfile } = await import("./profiles.ts");
  const { setNativeAccountProjection, hasWatchClockWarning } = await import("./store.ts");
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const { ownerProfileId, scope, watches } = doc.nativeSync;
  Object.values(watches[ownerProfileId].log)[0].resume_at = Math.floor(Date.now() / 1000) + 90_000;
  const view = projectNativeSync(doc, scope);
  const roster = view.profiles.map(p => ({ ...p, look: {}, restricted: false }));
  try {
    setNativeProfiles(scope, roster);
    setNativeAccountProjection(view);
    setActiveProfile(ownerProfileId);
    assert.equal(hasWatchClockWarning(), true);
    setActiveProfile(roster.find(p => !p.main).id);
    assert.equal(hasWatchClockWarning(), false);
    setActiveProfile(ownerProfileId);
    setNativeProfiles(scope, roster.map(p => ({ ...p, binding: "changed" })));
    assert.equal(hasWatchClockWarning(), false);
    setNativeProfiles(scope, roster);
    setNativeAccountProjection(null);
    assert.equal(hasWatchClockWarning(), false);
  } finally {
    setNativeAccountProjection(null);
    setNativeProfiles("", null);
  }
});
