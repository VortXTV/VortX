import { admit, seedOwned, Locks } from "./auth-adoption.fixtures.mjs";
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const local = new Map();
const session = new Map();
const storage = (values) => ({
  get length() { return values.size; },
  key: (index) => [...values.keys()][index] ?? null,
  getItem: (key) => values.get(key) ?? null,
  setItem: (key, value) => values.set(key, String(value)),
  removeItem: (key) => values.delete(key),
});
globalThis.localStorage = storage(local);
globalThis.sessionStorage = storage(session);
globalThis.document = Object.assign(new EventTarget(), {
  visibilityState: "visible",
  documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } },
});
globalThis.window = new EventTarget();
globalThis.matchMedia = () => ({ matches: false });
Object.defineProperty(globalThis, "navigator", { configurable: true, value: { onLine: true, locks: new Locks() } });
local.set("vortx.web.profiles.v1", JSON.stringify([{ id: "owner", name: "Owner" }]));
local.set("vortx.web.activeProfile.v1", "owner");

const realTimeout = globalThis.setTimeout;
const realClearTimeout = globalThis.clearTimeout;
const realNow = Date.now;
let now = 1_790_000_000_000;
let nextTimer = 0;
const timers = new Map();
globalThis.setTimeout = (fn, delay = 0) => {
  const id = ++nextTimer;
  timers.set(id, { fn, at: now + delay });
  return id;
};
globalThis.clearTimeout = (id) => timers.delete(id);
Date.now = () => now;
const settle = async () => { for (let i = 0; i < 20; i++) await new Promise((r) => realTimeout(r, 1)); };
const until = async (predicate, message) => {
  for (let i = 0; i < 100 && !predicate(); i++) await new Promise((r) => realTimeout(r, 2));
  assert.ok(predicate(), message);
};
const advance = async (ms) => {
  const end = now + ms;
  for (;;) {
    const next = [...timers].filter(([, value]) => value.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
    if (!next) break;
    now = next[1].at;
    timers.delete(next[0]);
    next[1].fn();
    await settle();
  }
  now = end;
  await settle();
};

class FakeSocket {
  static instances = [];
  constructor(url) { this.url = url; this.closed = false; FakeSocket.instances.push(this); }
  open() { this.onopen?.(); }
  update(version) { this.onmessage?.({ data: JSON.stringify({ type: "updated", version }) }); }
  close() { this.closed = true; }
  disconnect() { this.closed = true; this.onclose?.(); }
}
globalThis.WebSocket = FakeSocket;

// Only the synchronous retry decision sees the test sample.
function disconnectWithSample(socket, sample) {
  const original = Math.random;
  try {
    Math.random = () => sample;
    socket.disconnect();
  } finally {
    Math.random = original;
  }
}

// Older TV browsers expose secure random bytes/WebCrypto but not randomUUID.
const nativeRandomUUID = Object.getOwnPropertyDescriptor(crypto, "randomUUID");
Object.defineProperty(crypto, "randomUUID", { configurable: true, value: undefined });
let vault = await import("./vault.ts");
let account = await import("./account.ts");
let store = await import("./store.ts");
let { addonOrder, captureMetadataScope } = await import("./addonOrder.ts");
let settings = await import("./settings.ts");
let profiles = await import("./profiles.ts");
let player = await import("./player.ts");
let { renderLibrary } = await import("../views/library.ts");
const nativeFixture = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8"));
const { sealDocument, openDocument } = vault.__syncCryptoTestHooks;
const { profileEditEventFingerprintSync, canonicalJSONHashSync } = await import("./nativeProfileEvents.ts");
const { applyHostIntent, createHostIntent } = await import("./nativeHostEdits.ts");
const { createProfileIntent, applyProfileIntent, applyAddonEventIntent } = await import("./nativeBrowserEvents.ts");
const { projectNativeSync } = await import("./nativeSyncProjection.ts");
let reloadGeneration = 0;
async function reloadAccountGraph(bootSession) {
  timers.clear(); // pending callbacks belong to the retired synthetic page
  // A real page reload retires the entire realm, not only account.ts while its old authority
  // subscription remains live. Keep synthetic durable bytes/timers, replace module/event lifetimes.
  const query = "?auth-fixture=realtime-reload-" + (++reloadGeneration);
  globalThis.window = new EventTarget();
  globalThis.document = Object.assign(new EventTarget(), {
    visibilityState: "visible", documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } },
  });
  // Explicit synthetic boot only: install an already-owned pair after retiring the old realm,
  // without publishing a new auth adoption to its still-imported Account subscriber.
  if (bootSession) seedOwned(bootSession, { local, tab: session });
  vault = await import("./vault.ts" + query);
  account = await import("./account.ts" + query);
  store = await import("./store.ts" + query);
  ({ addonOrder, captureMetadataScope } = await import("./addonOrder.ts" + query));
  settings = await import("./settings.ts" + query);
  profiles = await import("./profiles.ts" + query);
  player = await import("./player.ts" + query);
  ({ renderLibrary } = await import("../views/library.ts" + query));
  return account;
}
const json = (value, status = 200) => new Response(JSON.stringify(value), {
  status, headers: { "content-type": "application/json" },
});
let accountCount = 0;
const makeSession = () => {
  const id = `synthetic-sync-${++accountCount}`;
  return { token: `synthetic-token-${id}`, account: { id, email: `${id}@example.test`, username: id },
    dataKey: new Uint8Array(32).fill(accountCount) };
};
const legacyDoc = (accent = "vortx") => ({
  foreign: { preserve: true },
  vortx: { updatedAt: 10, profiles: [{ id: "remote-owner", name: "Owner", main: true,
    settings: { accent, playback: { audioLang: "en" } } }] },
});
const journalsFor = (s) => [...local.entries()].filter(([key, raw]) => {
  if (!key.startsWith("vortx.web.sync-intents.v1.") || key.endsWith(".owner")) return false;
  return JSON.parse(raw).accountId === s.account.id;
});

async function serverFor(s, initial = legacyDoc()) {
  let version = 20;
  let document;
  const requests = [];
  const puts = [];
  let nextGetGate;
  let nextPutGate;
  let nextPutDelay = 0;
  let failures = 0;
  let lostResponses = 0;
  let getFailures = 0;
  let conditional = true;
  let upgradeRequired = false;
  let writeReconnectRequired = false;
  let activeGets = 0;
  let maxGets = 0;
  let activePuts = 0;
  let maxPuts = 0;
  const seal = async (doc) => sealDocument(s.dataKey, new TextEncoder().encode(JSON.stringify(doc)), s.account.id, version, false);
  document = await seal(initial);
  const fetch = async (input, init = {}) => {
    const url = String(input);
    if (!url.startsWith("https://api.vortx.tv/")) {
      return json({ id: "synthetic-addon", name: "Synthetic", resources: [], types: [], catalogs: [] });
    }
    assert.equal(init.headers.authorization, `Bearer ${s.token}`);
    assert.ok(!url.includes(s.token), "HTTP bearer never appears in a URL");
    requests.push({ method: init.method ?? "GET", headers: init.headers });
    if (init.method === "PUT") {
      activePuts++; maxPuts = Math.max(maxPuts, activePuts);
      const body = JSON.parse(init.body);
      assert.ok(Object.hasOwn(body, "baseRevision"), "every writer carries a candidate witness");
      assert.ok(body.baseRevision === null || (Number.isSafeInteger(body.baseRevision) && body.baseRevision >= 0));
      assert.equal(body.version, body.baseRevision === null ? 0 : body.baseRevision + 1);
      puts.push(body);
      const gate = nextPutGate; nextPutGate = undefined;
      const delay = nextPutDelay; nextPutDelay = 0;
      if (delay) await new Promise((r) => realTimeout(r, delay));
      if (gate) await gate;
      activePuts--;
      if (upgradeRequired) return json({ error: "upgrade_required", accepted: false }, 426);
      if (writeReconnectRequired) return json({ error: "unauthenticated" }, 401);
      if (failures) { failures--; return json({ error: "synthetic offline" }, 503); }
      const accepted = body.baseRevision === version && body.version === version + 1;
      if (accepted) { version = body.version; document = body.document; }
      if (lostResponses) { lostResponses--; throw new Error("synthetic response lost after storage"); }
      return json({ ok: true, accepted, ...(!accepted ? { version } : {}) });
    }
    activeGets++; maxGets = Math.max(maxGets, activeGets);
    const result = { document, version };
    const gate = nextGetGate; nextGetGate = undefined;
    if (gate) await gate;
    activeGets--;
    if (getFailures) { getFailures--; throw new Error("synthetic readback offline"); }
    if (conditional && init.headers["if-none-match"] === `"${result.version}"`) return new Response(null, { status: 304 });
    return json(result);
  };
  globalThis.fetch = fetch;
  return {
    fetch, requests, puts,
    get version() { return version; },
    get maxGets() { return maxGets; },
    get maxPuts() { return maxPuts; },
    fail(count = 1) { failures = count; },
    losePutResponse(count = 1) { lostResponses = count; },
    failGet(count = 1) { getFailures = count; },
    conditional(value) { conditional = value; },
    requireUpgrade() { upgradeRequired = true; },
    requireWriteReconnect() { writeReconnectRequired = true; },
    holdGet() { let release; nextGetGate = new Promise((r) => { release = r; }); return release; },
    holdPut() { let release; nextPutGate = new Promise((r) => { release = r; }); return release; },
    delayNextPut(ms) { nextPutDelay = ms; },
    async remote(doc) { version++; document = await seal(doc); },
    async read() {
      const value = await openDocument(s.dataKey, document, s.account.id, version);
      assert.ok(value); return JSON.parse(new TextDecoder().decode(value));
    },
  };
}

test("automatic encrypted account sync uses sockets, clocks, network and durable storage", async (t) => {
  let stop;
  const clean = async () => {
    stop?.(); stop = undefined; await account.signOut(); timers.clear();
    document.visibilityState = "visible"; navigator.onLine = true;
    profiles.setActiveProfile(profiles.profiles()[0].id);
  };
  t.after(async () => {
    await clean(); globalThis.setTimeout = realTimeout; globalThis.clearTimeout = realClearTimeout; Date.now = realNow;
    if (nativeRandomUUID) Object.defineProperty(crypto, "randomUUID", nativeRandomUUID);
    else delete crypto.randomUUID;
  });

  for (const kind of ["legacy", "PIN", "roster PIN", "web only", "native", "native implicit", "native second", "native dismiss", "native switch", "native back", "Kids"]) {
    await t.test("playing before sign-in and the first document keeps only this viewer: " + kind, async () => {
      await clean();
      local.clear(); session.clear();
      await reloadAccountGraph();
      const s = makeSession();
      const doc = kind.startsWith("native") ? structuredClone(nativeFixture.cases[0].document) :
        kind === "web only" ? { addons: [] } : legacyDoc();
      if (doc.nativeSync) {
        doc.nativeSync.scope = doc.nativeHostPreferences.scope = "account." + s.account.id;
      } else if (doc.vortx) {
        const row = doc.vortx.profiles[0];
        row.locked = kind.includes("PIN");
        row.pinHash = row.locked ? "fixture-only" : "";
        row.settings.isKids = kind === "Kids";
        if (kind === "Kids") doc.vortx.roster = [{ id: row.id, isKids: true }];
        if (kind === "roster PIN") doc.vortx.roster = [{ id: row.id, name: row.name, pin: row.pinHash }];
      }
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const switched = kind === "native switch" || kind === "native back";
      const id = kind === "native second" || switched ? Object.keys(doc.nativeSync.profiles).find(key => key !== doc.nativeSync.ownerProfileId)
        : profiles.activeProfileId();
      const dismissed = { id:"tt4985", type:"series", name:"Dismissed", resumeId:"tt4985:1:1" };
      if (kind !== "native implicit") profiles.setActiveProfile(id);
      else assert.equal(local.has("vortx.web.activeProfile.v1.account." + s.account.id), false);
      if (kind === "native dismiss") {
        store.recordProgress(dismissed, 14, 200, store.captureProgressAdmission(undefined, true));
        assert.equal(store.cwPosition(dismissed.resumeId), 14);
        now++;
      }
      assert.equal(profiles.activeProfileId(), id);
      await reloadAccountGraph(s);
      const server = await serverFor(s, doc);
      let started = false, releaseValidation;
      const validation = new Promise(resolve => { releaseValidation = resolve; });
      globalThis.fetch = async (input, init) => {
        if (!String(input).endsWith("/v1/auth/me")) return server.fetch(input, init);
        started = true;
        await validation;
        return json({ account: s.account });
      };
      const checking = account.ensureValidSession();
      await until(() => started, "sign-in check held");
      const play = store.captureProgressAdmission(undefined, true);
      if (kind === "native dismiss") {
        store.recordProgress(dismissed, 30, 200, play);
        assert.equal(store.cwPosition(dismissed.resumeId), 30);
        store.clearProgress(dismissed.id, dismissed.type);
        assert.equal(store.cwPosition(dismissed.resumeId), 0);
      }
      const edit = store.captureProgressAdmission();
      const revision = vault.sessionOwner().revision;
      assert.equal(play(), true, "local viewer can start before either response");
      if (kind === "native second" || kind === "native implicit") {
        const original = [...local.entries()], playing = { id:"tt4981", name:"In flight", type:"series", resumeId:"tt4981:1:3" };
        store.recordProgress(playing, 12, 260, play, "a".repeat(64));
        assert.equal(store.cwPosition(playing.resumeId), 12, "the pending secondary can see their play");
        assert.deepEqual(store.webProgressEntries(), [], "no progress for the owner's unscoped key");
        assert.deepEqual([...local.entries()], original, "no unbound journal or owner update");
      }
      releaseValidation();
      await checking;
      assert.ok(vault.sessionOwner().revision > revision, "the real sign-in check refreshed the account");
      assert.equal(play(), true, "same viewer during account refresh");
      assert.equal(play.refreshed?.(), true, "the running episode can renew while the document is still pending");
      assert.equal(play.confirmed?.(), false, "login validation does not stand in for the document");
      assert.equal(edit.refreshed, undefined);
      const release = server.holdGet();
      const pending = account.hydrateFromAccount(account.currentSession());
      await until(() => server.requests.length === 1, "document held");
      if (switched) {
        const original = profiles.activeProfileId();
        const picked = profiles.addProfile("Other", "🍿");
        assert.equal(profiles.activeProfileId(), picked.id);
        if (kind === "native back") profiles.setActiveProfile(original);
        assert.equal(play(), false, "switch retires the old player");
        const localPlay = store.captureProgressAdmission(undefined, true);
        assert.equal(localPlay(), true, "a local viewer can start a separate play");
        const title = { id:"tt4984", type:"movie", name:"Local film" };
        store.recordProgress(title, 17, 200, localPlay, "a".repeat(64));
        assert.equal(store.cwPosition(title.id), 17);
        assert.deepEqual(store.webProgressEntries(), []);
        release();
        await pending;
        assert.equal(profiles.activeProfileId(), id, "preserve the saved native selection");
        assert.equal(localPlay(), false, "local playback cannot inherit the saved native viewer");
        assert.equal(store.cwPosition(title.id), 0);
        assert.deepEqual(store.webProgressEntries(), []);
        await account.signOut();
        return;
      }
      const later = store.captureProgressAdmission(undefined, true);
      assert.equal(later(), true, "can also start between replies");
      const episode = { id:"tt4981", name:"In flight", type:"series", resumeId:"tt4981:1:3" };
      if (kind === "Kids") {
        store.recordProgress(episode, 116, 260, later);
        assert.deepEqual(store.webProgressEntries(), []);
        assert.equal([...local.keys()].some(key => key.startsWith("vortx.web.waiting-progress.")), false);
      }
      let repaints = 0;
      const changed = () => { repaints++; };
      window.addEventListener("vortx:profile-changed", changed);
      release();
      await pending;
      window.removeEventListener("vortx:profile-changed", changed);
      assert.equal(profiles.activeProfileId(), id);
      if (kind === "native dismiss") {
        assert.equal(store.cwPosition(dismissed.resumeId), 0, "an earlier saved spot must not undo a dismissal");
        now++;
        store.recordProgress(dismissed, 40, 200, play);
        assert.equal(store.cwPosition(dismissed.resumeId), 40, "a new watch may reappear");
      }
      if (kind === "native implicit") {
        assert.equal(store.cwPosition("tt4981:1:3"), 12, "the implicit main keeps its provisional position");
        assert.deepEqual(store.webProgressEntries().map(row => row.id), ["tt-saved"], "only the server's existing entry is journalled");
        const earlier = now;
        try {
          // The main fixture contains activity later than the default browser clock.
          now = store.webProgressEntries()[0].lastWatched + 1000;
          assert.equal(store.hasWatchClockWarning(), false);
          store.recordProgress({ id:"tt4981", name:"In flight", type:"series", resumeId:"tt4981:1:3" },
            260, 260, play, "a".repeat(64), () => "tt4981:1:4");
          assert.equal(store.continueWatching().find(row => row.resumeId === "tt4981:1:4")?.upNextAfter, "tt4981:1:3");
        } finally { now = earlier; }
      }
      if (kind === "native second") {
        assert.equal(store.cwPosition("tt4981:1:3"), 12, "pre-confirmation play stays with the verified secondary");
        assert.deepEqual(store.webProgressEntries(), [], "confirmation doesn't upload an earlier provisional sample");
        assert.equal(store.continueWatching().find(row => row.resumeId === "tt4981:1:3")?.position, 12);
        assert.equal(store.cwSource("series","tt4981","tt4981:1:3"), "a".repeat(64));
        const other = { id:"tt4982", type:"movie", name:"Other" };
        now++;
        store.recordProgress(other, 22, 150, play, "b".repeat(64));
        assert.equal(store.continueWatching()[0].resumeId, other.id, "order provisional and saved positions together");
        const finish = { id:"tt4983", name:"Another series", type:"series", resumeId:"tt4983:1:1" };
        store.recordProgress(finish, 95, 100, play, "d".repeat(64), () => "tt4983:1:2");
        assert.equal(store.continueWatching().find(row => row.resumeId === "tt4983:1:2")?.upNextAfter, finish.resumeId,
          "a provisional row from another show must not suppress a verified finish");
        assert.equal(store.cwPosition("tt4981:1:3"), 12);
        assert.equal(store.cwSource("movie",other.id,other.id), "b".repeat(64), "the held play cannot hide unrelated sources");
        const same = { id:"tt4981", name:"In flight", type:"series", resumeId:"tt4981:1:3" };
        store.recordProgress(same, 19, 260, play, "c".repeat(64));
        assert.equal(store.cwPosition(same.resumeId), 19);
        assert.equal(store.cwSource(same.type,same.id,same.resumeId), "c".repeat(64));
      }
      if (kind === "Kids") {
        assert.equal(later.childPlayback?.(), true);
        assert.equal(repaints, 1, "request a new stream list after confirming the same child");
        assert.equal(store.cwPosition(episode.resumeId), 116, "the same child keeps the held play");
        now++;
        store.recordProgress(episode, 121, 260, later);
        assert.equal(store.cwPosition(episode.resumeId), 121, "a confirmed tick belongs to the child");
        assert.deepEqual(store.webProgressEntries(), []);
        assert.deepEqual(store.continueWatching(), []);
        await account.hydrateFromAccount(account.currentSession());
        assert.equal(later.childPlayback?.(), true);
      }
      for (const grant of [play, later]) {
        assert.equal(grant(), true, "same selected viewer after first document");
        assert.equal(grant.confirmed?.(), true, "can renew the episode list");
        assert.equal(grant.refreshed?.(), false, "provisional renewal ends at confirmation");
        if (kind.includes("PIN")) assert.equal(grant.retainedPlayback?.(), true);
      }
      if (kind !== "web only") assert.equal(edit(), false, "do not transfer edit authority");
      if (kind === "native second") {
        profiles.setActiveProfile(doc.nativeSync.ownerProfileId);
        assert.equal(play(), false);
        assert.equal(store.cwPosition("tt4981:1:3"), 0, "neither the provisional nor the bound position belongs to the owner");
        assert.equal(store.cwPosition("tt4982"), 0);
        assert.equal(store.continueWatching().some(row => row.resumeId === "tt4983:1:2"), false);
      }
      if (kind === "Kids") {
        await reloadAccountGraph(s);
        await serverFor(s, doc);
        await account.hydrateFromAccount(account.currentSession());
        assert.equal(store.cwPosition(episode.resumeId), 121, "the child can resume after reloading");
        assert.deepEqual(store.webProgressEntries(), []);
        assert.deepEqual(store.continueWatching(), []);
      }
      await account.signOut();
      assert.equal(play(), false, "sign-out retires the grant");
    });
  }

  for (const route of ["select B", "return A", "native in another tab", "account settings", "same-ID main replaced", "native replaces legacy main"]) {
    await t.test("pending playback follows only the selected viewer: " + route, async () => {
      await clean(); local.clear(); session.clear();
      await reloadAccountGraph();
      const s = makeSession(), native = route === "native in another tab";
      const doc = native ? structuredClone(nativeFixture.cases[0].document) : legacyDoc();
      if (native) {
        doc.nativeSync.scope = doc.nativeHostPreferences.scope = "account." + s.account.id;
      } else {
        const primary = doc.vortx.profiles[0];
        Object.assign(primary, { locked: false, pinHash: "" });
        primary.settings.isKids = false;
        if (route === "same-ID main replaced" || route === "native replaces legacy main") primary.id = profiles.activeProfileId();
        doc.vortx.profiles.push({ ...primary, id: "another", main: false, name: "Second" });
      }
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const a = profiles.activeProfileId();
      profiles.setActiveProfile(a);
      await reloadAccountGraph(s);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      const start = () => store.captureProgressAdmission(undefined, true);
      const first = start();
      assert.equal(first(), true);
      if (native) {
        local.set("vortx.web.activeProfile.v1.account." + s.account.id, "other-viewer");
        assert.equal(first(), false);
        return;
      }
      if (route === "account settings") {
        globalThis.fetch = async () => json({ ok: true });
        const result = await vault.activate2fa(account.currentSession(), "111111");
        assert.equal(result.status, "persisted");
        assert.equal(first(), false, "a settings write is not /me");
        return;
      }
      if (route === "native replaces legacy main") {
        const replaced = structuredClone(nativeFixture.cases[0].document);
        replaced.nativeSync.scope = replaced.nativeHostPreferences.scope = "account." + s.account.id;
        await serverFor(s, replaced);
        await account.hydrateFromAccount(account.currentSession());
        assert.equal(first(), false, "a new native main cannot inherit another main's play");
        return;
      }
      if (route === "same-ID main replaced") doc.vortx.profiles[0].id = "new-owner";
      else {
        profiles.setActiveProfile("another");
        assert.equal(profiles.activeProfileId(), "another");
        assert.equal(first(), false);
        if (route === "return A") profiles.setActiveProfile(a);
        assert.equal(first(), false, "returning to A never revives the old play");
      }
      const latest = start();
      await serverFor(s, doc);
      await account.hydrateFromAccount(account.currentSession());
      assert.equal(first(), false);
      assert.equal(latest.confirmed?.(), route !== "same-ID main replaced");
    });
  }

  for (const offline of [false, true]) {
    await t.test("protected playback keeps every saved episode across picks and reloads, offline " + offline, async () => {
      await clean();
      local.clear(); session.clear();
      await reloadAccountGraph();
      const s = makeSession(), doc = legacyDoc(), row = doc.vortx.profiles[0];
      Object.assign(row, { locked: true, pinHash: "fixture-only" });
      row.settings.isKids = false;
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      profiles.setActiveProfile(profiles.activeProfileId());
      const episode = number => ({ id: "tt4478", type: "series", name: "Show", resumeId: "tt4478:1:" + number });
      const grant = () => store.captureProgressAdmission(undefined, true);
      store.recordProgress(episode(3), 106, 260, grant());
      store.recordProgress(episode(5), 66, 260, grant());
      store.recordProgress(episode(3), 0, 260, grant());
      const check = () => {
        assert.equal(store.cwPosition(episode(3).resumeId), 106, "episode three");
        assert.equal(store.cwPosition(episode(5).resumeId), 66, "episode five");
        assert.equal(store.continueWatching().length, 1, "one series card");
        assert.deepEqual(store.homeProfile(s.account.id).history(), [], "no recommendation history");
      };
      check();
      await reloadAccountGraph(s);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      if (!offline) {
        await serverFor(s, doc);
        await account.hydrateFromAccount(account.currentSession());
      }
      assert.equal(grant().retainedPlayback?.(), true);
      check();
      const before = [...local.entries()];
      store.recordProgress(episode(3), 255, 260, grant(), undefined, () => episode(4).resumeId);
      assert.equal(store.cwPosition(episode(3).resumeId), 0);
      assert.equal(store.cwPosition(episode(5).resumeId), 66);
      if (offline) assert.deepEqual([...local.entries()], before, "unconfirmed plays do not write");
    });
  }

  for (const kind of ["PIN", "Kids"]) {
    await t.test("a replacement main cannot inherit the running " + kind + " viewer's episode", async () => {
      await clean();
      local.clear(); session.clear();
      const s = makeSession(), doc = legacyDoc(), row = doc.vortx.profiles[0];
      row.locked = kind === "PIN";
      row.pinHash = row.locked ? "not-a-real-pin" : "";
      row.settings.isKids = !row.locked;
      doc.vortx.roster = [{ id: row.id, isKids: !row.locked, pin: row.pinHash }];
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const id = profiles.activeProfileId();
      profiles.setActiveProfile(id);
      const priorEpisode = { id:"tt4981", name:"Title", type:"series", resumeId:"tt4981:1:3" };
      store.recordProgress(priorEpisode, 106, 260, store.captureProgressAdmission(undefined, true));
      assert.equal(store.cwPosition(priorEpisode.resumeId), 106);
      assert.ok(!JSON.stringify([...local.entries()]).includes("not-a-real-pin"));
      await reloadAccountGraph(s);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      const play = store.captureProgressAdmission(undefined, true);
      assert.equal(play(), true);
      row.id = doc.vortx.roster[0].id = "another-main";
      await serverFor(s, doc);
      await account.hydrateFromAccount(account.currentSession());
      assert.equal(profiles.activeProfileId(), id, "main still has the same local ID");
      assert.equal(play(), false, "remote main changed");
      assert.equal(play.confirmed?.(), false);
      assert.equal(store.cwPosition(priorEpisode.resumeId), 0, "the replacement main has its own progress");
    });
  }

  for (const overlay of [false, true]) {   // Kids title, including a fresh page with a saved selection.
    await t.test("Kids can resume just the opened title after restart, overlay=" + overlay, async () => {
      await clean();
      local.clear(); session.clear();
      await reloadAccountGraph();
      const s = makeSession(), doc = legacyDoc();
      const main = doc.vortx.profiles[0];
      Object.assign(main, { locked: false, pinHash: "" });
      main.settings.isKids = !overlay;
      const child = overlay ? { id: "child-1", name: "Kid", locked: false, pinHash: "", settings: { isKids: true } } : main;
      if (overlay) doc.vortx.profiles.push(child);
      const sibling = { id: "child-2", name: "Sibling", locked: false, pinHash: "", settings: { isKids: true } };
      doc.vortx.profiles.push(sibling);
      doc.vortx.roster = doc.vortx.profiles.map(row => ({ id: row.id, name: row.name, isKids: row.settings.isKids }));
      const film = { id: "tt6655", type: "movie", name: "Movie", resumeId: "tt6655" };
      const e3 = { id: "tt6656", type: "series", name: "Show", resumeId: "tt6656:1:3" };
      const saved = [film, e3].map(row => ({ ...row, v: row.resumeId, t: 100, d: 500, lastWatched: now - 1000 }));
      doc.vortx.continueWatching = overlay ? saved.map(row => ({ ...row, t: 286 })) : saved;
      doc.webProgress = { byProfile: { [sibling.id]: saved.map(row => ({ ...row, t: 239 })) } };
      if (overlay) doc.webProgress.byProfile[child.id] = saved;
      const server = await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const owner = profiles.activeProfileId();
      if (overlay) profiles.setActiveProfile(child.id);
      const active = profiles.activeProfileId();
      profiles.setActiveProfile(active);
      const old = "vortx.web.cw.v1";
      const shared = old + (overlay ? "." + child.id : "");
      const stale = JSON.stringify([{ ...film, id: "tt6657", resumeId: "tt6657", position: 311, duration: 500, updatedAt: now }]);
      local.set(shared, stale);
      const prior = !overlay && canonicalJSONHashSync([s.account.id, profiles.profiles()[0].playbackMain], "playback-progress-v1");
      if (!overlay) local.set(old + ".held." + prior, stale);
      const spot = (filmAt, episodeAt) => {
        assert.equal(store.cwPosition("tt6657"), 0, "no ownership proof in a shared or former PIN slot");
        assert.equal(local.get(shared), stale);
        if (!overlay) assert.equal(local.get(old + ".held." + prior), stale);
        assert.equal(store.cwPosition(film.id), filmAt);
        assert.equal(store.cwResumeId(e3.id), e3.resumeId);
        assert.equal(store.cwPosition(e3.resumeId), episodeAt);
        assert.deepEqual(store.cwProgressForEpisodes([e3.id + ":1:2", e3.resumeId, "imdb:" + e3.resumeId]),
          [0, episodeAt / 500, 0]);
        assert.deepEqual(store.continueWatching(), []);
        assert.equal(store.homeProfile(s.account.id), null);
        assert.deepEqual(store.webProgressEntries(), []);
        assert.deepEqual(store.webProgressTombstones(), []);
        assert.equal(store.cwSource(e3.type, e3.id, e3.resumeId), undefined);
      };
      spot(100, 100);
      const play = store.captureProgressAdmission(e3, true);
      assert.equal(play.childPlayback?.(), true);
      store.recordProgress(e3, 11, 500, () => false);
      spot(100, 100);
      now += 1000;
      store.recordProgress(e3, 141, 500, play, "a".repeat(64));
      store.recordProgress(film, 165, 500, store.captureProgressAdmission(film, true));
      spot(165, 141);
      store.clearProgress(e3.id, "series");
      spot(165, 141);
      await advance(6000);
      assert.deepEqual(journalsFor(s), []);
      assert.deepEqual(server.puts, []);
      profiles.setActiveProfile(sibling.id);
      assert.equal(store.cwPosition(e3.resumeId), 239);
      assert.equal(play(), false);
      store.recordProgress(e3, 12, 500, play);
      assert.equal(store.cwPosition(e3.resumeId), 239);
      profiles.setActiveProfile(active);
      await reloadAccountGraph(s);
      spot(165, 141);
      await account.hydrateFromAccount(account.currentSession());
      spot(165, 141);
      if (overlay) {
        profiles.setActiveProfile(owner);
        assert.equal(store.cwPosition(e3.resumeId), 286, "the adult still owns the adult position");
        profiles.setActiveProfile(active);
        spot(165, 141);
      }
      store.recordProgress(e3, 500, 500, store.captureProgressAdmission(e3, true), undefined, () => e3.id + ":1:4");
      assert.equal(store.cwResumeId(e3.id), e3.id + ":1:4");
      assert.deepEqual(store.webProgressTombstones(), []);
      await reloadAccountGraph(s);
      await account.hydrateFromAccount(account.currentSession());
      assert.equal(store.cwPosition(e3.resumeId), 0, "a stale account copy cannot revive a finished episode");
      assert.equal(store.cwPosition(film.id), 165);
      const running = store.captureProgressAdmission(e3, true);
      child.locked = true; child.pinHash = "changed-fixture";
      assert.equal(account.applySyncDoc(doc), true);
      assert.equal(running(), false);
      store.recordProgress(e3, 9, 500, running);
      assert.equal(store.cwPosition(e3.resumeId), 0);
      assert.equal(store.cwResumeId(e3.id), null);
      assert.equal(store.cwPosition(film.id), 0);
      assert.equal(local.get(shared), stale, "a denied child cannot hydrate the shared key either");
      const other = makeSession();
      await reloadAccountGraph(other);
      assert.equal(store.cwPosition(film.id), 0, "same local IDs under another account");
      child.locked = false; child.pinHash = "";
      delete doc.webProgress; delete doc.vortx.continueWatching;
      await serverFor(other, doc);
      await account.hydrateFromAccount(account.currentSession());
      profiles.setActiveProfile(active);
      assert.equal(store.captureProgressAdmission(film, true).childPlayback?.(), true);
      assert.equal(store.cwPosition(film.id), 0, "no account-to-account carryover");
      const beforeAdult = store.captureProgressAdmission(film, true);
      store.recordProgress(film, 74, 500, beforeAdult);
      child.settings.isKids = doc.vortx.roster.find(row => row.id === child.id).isKids = false;
      assert.equal(account.applySyncDoc(doc), true);
      assert.equal(beforeAdult(), false);
      assert.equal(store.cwPosition(film.id), 0, "the new adult cannot inherit the Kids play");
    });
  }

  for (const change of ["removed then reinstalled", "unchanged", "pin", "age limit", "conflict", "restricted", "deleted", "malformed", "other profile"]) {
    await t.test("a selected legacy Kids viewer can open only the requested title: " + change, async () => {
      await clean();
      local.clear(); session.clear();
      const s = makeSession(), doc = legacyDoc(), row = doc.vortx.profiles[0];
      Object.assign(row, { locked: false, pinHash: "" });
      row.settings.isKids = true;
      doc.vortx.roster = [{ id: row.id, isKids: true }];
      const url = "https://titles.invalid/manifest.json";
      doc.vortx.addons = [{ transportUrl: url, name: "Titles" }];
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const input = [{ transportUrl: url }];
      const open = () => addonOrder(input, "stream", "title");
      const current = open();
      assert.equal(current.current(), true);
      assert.deepEqual(current.addons, input);
      assert.equal(current.editable, false);
      assert.equal(addonOrder(input, "search").current(), false);
      assert.equal(addonOrder(input, "stream").current(), false, "no speculative access");
      const id = profiles.activeProfileId();
      const before = [...local.entries()];
      const play = store.captureProgressAdmission(undefined, true);
      assert.equal(play.childPlayback?.(), true);
      assert.equal(store.captureProgressAdmission().childPlayback, undefined, "no grant for speculative listings");
      const episode = { id: "tt6789", name: "Kids", type: "series", resumeId: "tt6789:1:2" };
      store.recordProgress(episode, 52, 100, play);
      assert.equal(store.cwPosition(episode.resumeId), 52, "resume within this sitting");
      assert.deepEqual(store.webProgressEntries(), []);
      const keys = [...local.keys()].filter(key => key.startsWith("vortx.web.kids-progress.v1."));
      assert.equal(keys.length, 1, "only one private slot");
      assert.deepEqual([...local.entries()].filter(([key]) => key !== keys[0]), before, "no adult or account progress");
      assert.deepEqual(JSON.parse(local.get(keys[0])), [{ id: episode.id, type: episode.type, resumeId: episode.resumeId,
        name: episode.id, position: 52, duration: 100, updatedAt: now }]);
      const second = doc.vortx.roster[0];
      if (change === "removed then reinstalled") {
        const empty = structuredClone(doc);
        empty.vortx.addons = [];
        empty.webAddonRemovals = [url];
        assert.ok(account.applySyncDoc(empty));
        assert.ok(!store.installedUrls().includes(url), "withdrawal took effect");
        await store.addAddon(url);
        assert.ok(store.installedUrls().includes(url));
        assert.equal(current.current(), false, "the old source cannot regain its grant");
        assert.equal(open().current(), true, "a new press can use the installed source");
        return;
      }
      if (change === "pin") Object.assign(row, {locked: true, pinHash: "changed-fixture"});
      if (change === "age limit") second.parental = { maturityCeiling: 12 };
      if (change === "conflict") second.isKids = false;
      if (change === "malformed") second.isKids = "true";
      if (change === "restricted") second.restricted = true;
      if (change === "deleted") second.deleted = true;
      if (change === "other profile") local.set("vortx.web.activeProfile.v1", id + "-missing");
      else assert.equal(account.applySyncDoc(doc), true);
      assert.equal(open().current(), change === "unchanged");
      assert.equal(current.current(), change === "unchanged", "the original explicit episode grant");
      assert.equal(play.childPlayback?.(), change === "unchanged");
      if (change === "unchanged") {
        assert.equal(store.cwPosition(episode.resumeId), 52);
        for (const libraryOnly of [true, false]) {
          window.dispatchEvent(new CustomEvent("vortx:addons-changed", { detail: { libraryOnly } }));
          assert.equal(current.current(), true, "household progress does not retire a child's active episode");
        }
        assert.equal(addonOrder(input, "stream").current(), false);
        assert.equal(addonOrder(input, "search").current(), false);
        store.recordProgress(episode, 100, 100, play, undefined, () => "tt6789:1:3");
        assert.equal(store.cwPosition(episode.resumeId), 0);
        assert.equal(store.cwResumeId(episode.id), "tt6789:1:3", "retain Next for this title");
        assert.deepEqual(store.continueWatching(), []);
        assert.deepEqual(store.webProgressTombstones(), []);
        assert.deepEqual(store.webProgressEntries(), []);
      } else {
        assert.equal(store.cwPosition(episode.resumeId), 0);
      }
    });
  }

  for (const secondary of [false, true]) {
    await t.test("a returning PIN viewer keeps the exact file while sync is pending, secondary=" + secondary, async () => {
      await clean();
      local.clear(); session.clear();
      await reloadAccountGraph();
      const s = makeSession(), doc = legacyDoc(), main = doc.vortx.profiles[0];
      Object.assign(main, { locked: false, pinHash: "" });
      main.settings.isKids = false;
      const row = secondary ? { id: "secondary", name: "Second", settings: { isKids: false } } : main;
      if (secondary) doc.vortx.profiles.push(row);
      Object.assign(row, { locked: true, pinHash: "fixture-only" });
      if (secondary) doc.vortx.roster = [{ id: main.id }, { id: row.id, pin: row.pinHash }];
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const id = secondary ? row.id : profiles.activeProfileId();
      profiles.setActiveProfile(id);
      const item = { id: "tt4479", name: "Test", type: "series", resumeId: "tt4479:1:2" };
      const watched = "a".repeat(64) + ":" + "b".repeat(64) + ":h1080";
      const release = () => store.cwSource(item.type, item.id, item.resumeId);
      store.recordProgress(item, 140, 1300, store.captureProgressAdmission(item, true), watched);
      assert.equal(release(), watched);
      await reloadAccountGraph(s);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      const before = [...local.entries()];
      assert.equal(store.cwPosition(item.resumeId), 140);
      assert.equal(release(), watched, "do not silently change team on an early Watch");
      assert.equal(store.cwSource(item.type, item.id, "tt4479:1:3"), undefined);
      assert.equal(profiles.ownProgressSlot(id), null);
      assert.deepEqual(store.homeProfile(s.account.id).history(), []);
      const confirmed = store.webProgressEntries();
      assert.deepEqual(confirmed.map(row => [row.v, row.t]), [[item.resumeId, 140]]);
      assert.ok(!JSON.stringify(confirmed).includes(watched));
      const play = store.captureProgressAdmission(item, true);
      assert.equal(play.confirmed?.(), false);
      store.recordProgress(item, 146, 1300, play, "c".repeat(64));
      assert.deepEqual([...local.entries()], before, "reading a file cannot authorise a write");
      assert.deepEqual(store.webProgressEntries(), confirmed, "the provisional file and tick stay local");
      await account.hydrateFromAccount(account.currentSession());
      assert.equal(play.confirmed?.(), true);
      assert.equal(release(), "c".repeat(64), "a newly played file stays with this sitting");
      await reloadAccountGraph(s);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      assert.equal(release(), watched, "a provisional sample never overwrites the saved choice");
      local.set("vortx.web.activeProfile.v1", "absent");
      assert.equal(release(), undefined, "stale selection cannot resolve a file");
      local.set("vortx.web.activeProfile.v1", id);
      const roster = JSON.parse(local.get("vortx.web.profiles.v1"));
      delete roster.find(entry => entry.id === id).playbackOnly;
      local.set("vortx.web.profiles.v1", JSON.stringify(roster));
      await reloadAccountGraph(s);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      assert.equal(store.captureProgressAdmission(item, true)(), false);
      assert.equal(release(), undefined, "an unmarked old row cannot claim a stored file");
    });
  }

  await t.test("an unchanged protected viewer can resume the same release after a page reload", async () => {
    await clean();
    local.clear(); session.clear();
    const s = makeSession(), doc = legacyDoc(), row = doc.vortx.profiles[0];
    Object.assign(row, { locked: true, pinHash: "fixture-only" });
    row.settings.isKids = false;
    doc.vortx.roster = [{ id: row.id, name: row.name, pin: row.pinHash }];
    await serverFor(s, doc);
    await admit(vault, s, account);
    await account.hydrateFromAccount(s);
    profiles.setActiveProfile(profiles.activeProfileId());
    const item = { id: "tt445", name: "Test", type: "series", resumeId: "tt445:1:2" };
    const file = "a".repeat(64);
    const release = () => store.cwSource("series", item.id, item.resumeId);
    store.recordProgress(item, 140, 1300, store.captureProgressAdmission(undefined, true), file);
    assert.equal(release(), file);
    assert.equal(JSON.stringify(store.webProgressEntries()).includes(file), false);
    await reloadAccountGraph(s);
    await account.hydrateFromAccount(account.currentSession());
    assert.equal(store.cwPosition(item.resumeId), 140);
    assert.equal(release(), file, "keep the release on the exact local position");
    assert.deepEqual(store.homeProfile(s.account.id).history(), []);
    assert.equal(profiles.ownProgressSlot(profiles.activeProfileId()), null);
    row.pinHash = doc.vortx.roster[0].pin = "changed-fixture";
    assert.equal(account.applySyncDoc(doc), true);
    assert.equal(release(), undefined, "revocation hides the release immediately");
    assert.equal(store.cwPosition(item.resumeId), 0);
  });

  for (const offline of [false, true]) await t.test("same protected viewer can resume and see Up next " +
      (offline ? "locally before sync" : "after confirmation"), async () => {
    await clean();
    local.clear(); session.clear();
    const s = makeSession(), doc = legacyDoc(), row = doc.vortx.profiles[0];
    Object.assign(row, { locked: true, pinHash: "fixture-only" });
    row.settings.isKids = false;
    doc.vortx.roster = [{id:row.id, name:row.name, pin:row.pinHash}];
    await serverFor(s, doc);
    await admit(vault, s, account);
    await account.hydrateFromAccount(s);
    profiles.setActiveProfile(profiles.activeProfileId());
    if (offline) await reloadAccountGraph(s);
    const start = store.captureProgressAdmission(undefined, true);
    assert.equal(start.retainedPlayback?.(), true);
    const before = [...local.entries()];
    const item = { id: "tt4478", name: "Test", type: "series", resumeId: "tt4478:1:1" };
    const file = "a".repeat(64);
    store.recordProgress(item, 57, 100, start, file);
    assert.equal(store.cwPosition(item.resumeId), 57);
    assert.equal(store.cwSource("series", item.id, item.resumeId), file);
    assert.equal(store.homeProfile(s.account.id).playbackHistory()[0].position, 57);
    assert.deepEqual(store.homeProfile(s.account.id).history(), [], "no recommendation history from a playback-only grant");
    assert.equal(store.continueWatching()[0].resumeId, item.resumeId);
    if (offline) {
      assert.deepEqual(store.webProgressEntries(), []);
      assert.deepEqual([...local.entries()], before);
    } else {
      assert.equal(store.webProgressEntries()[0].t, 57, "a confirmed viewer keeps normal progress sync");
      row.name = "Updated";
      assert.equal(account.applySyncDoc(doc), true);
    }
    assert.equal(store.cwPosition(item.resumeId), 57);
    store.recordProgress(item, 95, 100, start, file, () => "tt4478:1:2");
    assert.equal(store.cwPosition(item.resumeId), 0);
    assert.equal(store.cwSource("series", item.id, item.resumeId), undefined);
    assert.equal(store.continueWatching()[0].upNextAfter, item.resumeId);
    const next = "tt4478:1:2";
    assert.equal(store.continueWatching()[0].resumeId, next);
    assert.equal(store.cwSource("series", item.id, next), undefined, "a new episode has no exact-link retry");
    assert.equal(store.cwSource("series", item.id, next, previous => previous === next), undefined);
    assert.equal(store.cwSource("series", item.id, next, previous => previous === item.resumeId), file);
    assert.equal(JSON.stringify(store.webProgressEntries()).includes(file), false, "the release stays local");
    assert.equal(store.webProgressTombstones().length > 0, !offline);
    store.clearProgress(item.id);
    assert.deepEqual(store.continueWatching(), []);
    if (offline) {
      assert.deepEqual([...local.entries()], before);
      return;
    }
    store.recordProgress(item, 35, 100, start, file);
    const stored = store.webProgressEntries();
    row.pinHash = doc.vortx.roster[0].pin = "different-fixture";
    assert.equal(account.applySyncDoc(doc), true);
    assert.equal(start(), false);
    assert.equal(store.cwPosition(item.resumeId), 0);
    assert.deepEqual(store.continueWatching(), []);
    assert.deepEqual(store.webProgressEntries(), stored, "rejecting a viewer does not edit the shared store");
    await reloadAccountGraph(s);
    assert.equal(account.currentSession()?.account.id, s.account.id);
    assert.equal(store.captureProgressAdmission(undefined, true)(), false, "a previously revoked copy cannot self-admit after reload");
  });

  for (const kind of ["own PIN", "paired PIN", "kids", "changed account", "switched viewer", "unknown limit", "last known restriction"]) {
    await t.test("open the last local viewer before the first roster arrives: " + kind, async () => {
      await clean();
      local.clear(); session.clear();
      const s = makeSession(), doc = legacyDoc();
      const row = doc.vortx.profiles[0], kids = kind === "kids";
      row.locked = !kids;
      row.pinHash = kids ? "" : "fixture-only-locked";
      row.settings.isKids = kids;
      if (kind === "paired PIN") doc.vortx.roster = [{id:row.id, pin:row.pinHash}];
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const id = profiles.activeProfileId();
      profiles.setActiveProfile(id);
      assert.equal(profiles.movieCountSlot(id), null);
      const key = "vortx.web.profiles.v1";
      const rows = JSON.parse(local.get(key));
      assert.equal(rows[0].recommendationSlot, "retired");
      if (kind === "unknown limit") {
        rows[0].parental = { maturityCeiling: 12 };
        local.set(key, JSON.stringify(rows));
      }
      if (kind === "last known restriction") {
        row.maturityCeiling = 12;
        assert.equal(account.applySyncDoc(doc), true);
        assert.equal(store.captureProgressAdmission(undefined, true)(), false);
      }
      const same = kind !== "changed account" && kind !== "unknown limit" && kind !== "last known restriction";
      const boot = kind === "changed account" ? makeSession() : s;
      await reloadAccountGraph(boot);
      assert.equal(account.currentSession()?.account.id, boot.account.id);
      const receipt = store.captureProgressAdmission(undefined, true);
      assert.equal(receipt(), same, "the selected local viewer can play immediately");
      assert.equal(profiles.movieCountSlot(id), null);
      assert.equal(!!receipt.retainedPlayback?.(), same && !kids);
      if (same) {
        const before = [...local.entries()];
        store.recordProgress({ id: "tt4478", name: "Test", type: "series", resumeId: "tt4478:1:1" }, 57, 100, receipt);
        assert.deepEqual([...local.entries()], before, "a local playback check cannot grant account writes");
        if (kids) assert.ok(addonOrder([], "stream", "title").current());
      }
      if (!same) return;
      if (kind === "switched viewer") local.set("vortx.web.activeProfile.v1", "missing");
      else await account.signOut();
      assert.equal(receipt(), false, "a change revokes the local play");
    });
  }

  for (const kind of ["legacy", "sparse", "native", "locked", "kids", "other main", "other selected", "sign out"]) {
    await t.test("first account reply during a mounted play: " + kind, async () => {
      await clean();
      local.clear(); session.clear();
      const s = makeSession();
      await reloadAccountGraph(s);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      const owner = profiles.profiles()[0];
      profiles.setActiveProfile(owner.id);
      const native = kind === "native" || kind === "other selected";
      const doc = native ? structuredClone(nativeFixture.cases[0].document) : legacyDoc();
      if (native) {
        const scope = doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
        if (kind === "other selected") {
          const other = Object.keys(doc.nativeSync.profiles).find(id => id !== doc.nativeSync.ownerProfileId);
          assert.ok(other);
          local.set("vortx.web.activeProfile.v1." + scope, other);
        }
      } else if (kind !== "sparse") {
        const row = doc.vortx.profiles[0];
        row.locked = kind === "locked";
        row.pinHash = row.locked ? "fixture-only" : "";
        row.settings.isKids = kind === "kids";
        if (kind === "other main") {
          const prior = { ...owner, recommendationSlot: canonicalJSONHashSync(JSON.stringify("prior-owner"), "home-main-v1") };
          local.set("vortx.web.profiles.v1", JSON.stringify([prior]));
          await reloadAccountGraph(s);
          assert.equal(account.currentSession()?.account.id, s.account.id);
        }
      }
      const server = await serverFor(s, doc), release = server.holdGet();
      const sync = account.hydrateFromAccount(s);
      await until(() => server.requests.length === 1, "first roster held");
      const play = store.captureProgressAdmission(undefined, true);
      const pending = store.captureProgressAdmission();
      assert.equal(play(), true);
      assert.equal(pending(), true);
      if (kind === "sign out") await account.signOut();
      release(); await sync;
      const same = ["legacy", "sparse", "native"].includes(kind);
      assert.equal(play(), same);
      assert.equal(pending(), false, "an outstanding edit keeps its original authority");
      if (!same) return;
      assert.equal(play.confirmed?.(), true);
      assert.equal(account.applySyncDoc(doc), true);
      assert.equal(play(), true, "repeat confirmation");
      const changed = structuredClone(doc);
      if (native) changed.nativeSync.profiles[changed.nativeSync.ownerProfileId].profile.pin = "fixture-only";
      else changed.vortx.profiles[0].id = "replacement-owner";
      assert.equal(account.applySyncDoc(changed), !native, "native PIN protection yields a partial projection");
      assert.equal(account.applySyncDoc(doc), true);
      assert.equal(play(), false, "returning to the same ID must not restore a retired play");
    });
  }

  for (const change of ["rename", "switch marker", "mismatch", "restricted", "unrecognized"]) {
    await t.test("the app roster may repeat the same protected viewer for playback only: " + change, async () => {
      await clean();
      const s = makeSession(), doc = legacyDoc();
      const row = doc.vortx.profiles[0];
      Object.assign(row, { locked: true, pinHash: "fixture-only" });
      row.settings.isKids = false;
      const profile = { id: row.id, name: row.name, pin: row.pinHash };
      doc.vortx.roster = [profile];
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const live = store.captureProgressAdmission(undefined, true);
      assert.equal(live(), true);
      assert.equal(live.retainedPlayback?.(), true);
      assert.equal(profiles.movieCountSlot(profiles.activeProfileId()), null);
      if (change === "rename") profile.name = "Renamed";
      if (change === "switch marker") profile.pin = row.pinHash = "another-fixture";
      if (change === "mismatch") profile.pin = "other-fixture";
      if (change === "restricted") profile.isKids = true;
      if (change === "unrecognized") profile.pin = { unknown: true };
      assert.equal(account.applySyncDoc(doc), true);
      assert.equal(live(), change === "rename");
      assert.equal(!!live.retainedPlayback?.(), change === "rename");
      assert.equal(profiles.movieCountSlot(profiles.activeProfileId()), null);
    });
  }

  for (const [index, change] of ["rename", "add", "pin", "remove", "kids", "another owner",
    "sparse rename", "sparse replacement", "sparse return"].entries()) {
    await t.test("a retired legacy viewer keeps playback only through an unrelated roster change: " + change, async () => {
      await clean();
      const s = makeSession(), doc = legacyDoc();
      const row = doc.vortx.profiles[0];
      if (!change.startsWith("sparse")) {
        row.locked = true;
        row.pinHash = "fixture-only-locked-a";
        row.settings.isKids = false;
        doc.vortx.profiles.push({ id: "secondary", name: "Another", locked: false, settings: { isKids: false } });
      }
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const scope = captureMetadataScope();
      const progress = store.captureProgressAdmission();
      const mounted = store.captureProgressAdmission(undefined, true);
      const id = profiles.activeProfileId();
      const version = profiles.retainedPlaybackRevision(id);
      const paints = [];
      const stop = settings.onSettingsChange(() => {
        paints.push(profiles.retainedPlaybackRevision(id));
        captureMetadataScope();
      });
      assert.equal(!!mounted.retainedPlayback?.(), !change.startsWith("sparse"));
      assert.equal(progress.retainedPlayback, undefined);
      assert.equal(scope(), true);
      assert.equal(progress(), true);
      assert.equal(profiles.movieCountSlot(id), null);
      if (change === "rename") doc.vortx.profiles[1].name = "Renamed";
      if (change === "add") doc.vortx.profiles.push({ id: "new", name: "New" });
      if (change === "pin") row.pinHash = "fixture-only-locked-b";
      if (change === "remove") { row.pinHash = ""; row.locked = false; }
      if (change === "kids") row.settings.isKids = true;
      if (change === "sparse rename") row.name = "Renamed";
      if (["another owner", "sparse replacement", "sparse return"].includes(change)) row.id = "another-main";
      assert.equal(account.applySyncDoc(doc), true);
      if (change === "sparse return") {
        row.id = "remote-owner";
        assert.equal(account.applySyncDoc(doc), true);
      }
      stop();
      const sameViewer = ["rename", "add", "sparse rename"].includes(change);
      assert.equal(!!mounted.retainedPlayback?.(), sameViewer && !change.startsWith("sparse"));
      if (sameViewer && version !== undefined) {
        assert.ok(paints.length > 0);
        assert.ok(paints.every(v => v === version));
      }
      if (!change.startsWith("sparse")) assert.equal(scope(), sameViewer);
      assert.equal(store.captureProgressAdmission()(), sameViewer || change === "remove",
        "a fresh player requires the original legacy viewer or positive confirmation");
      const title = "tt33333" + index;
      const episode = { id: title, type: "series", name: "Series", resumeId: title + ":1:2" };
      const before = store.webProgressTombstones();
      store.recordProgress(episode, 50, 100, progress);
      assert.equal(store.webProgressEntries().some(entry => entry.v === episode.resumeId), sameViewer);
      store.recordProgress(episode, 100, 100, progress);
      assert.equal(store.webProgressEntries().some(entry => entry.v === episode.resumeId), false);
      if (sameViewer) assert.notDeepEqual(store.webProgressTombstones(), before);
      else assert.deepEqual(store.webProgressTombstones(), before);
      assert.equal(progress(), sameViewer);
      if (change !== "remove") assert.equal(profiles.movieCountSlot(id), null);
      assert.equal([...local.values()].some(value => value.includes("fixture-only-locked")), false);
    });
  }

  await t.test("socket bursts coalesce delayed pulls, polling is conditional and foreground/online catches up", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    await admit(vault, s, account); stop = account.startAccountSync();
    assert.match(session.get("vortx.web.sync-client.v1"), /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/, "journal actors work without randomUUID");
    await until(() => account.accountSyncStatus().receivedVersion === 20, "initial account pull");
    const socket = FakeSocket.instances.at(-1);
    assert.equal(new URL(socket.url).searchParams.get("token"), s.token);
    assert.ok(![...local.values(), ...session.values()].some((v) => v.includes("/v1/sync/connect")), "socket URL is transient");
    const release = server.holdGet();
    await server.remote(legacyDoc("ocean")); socket.update(21);
    await until(() => server.requests.length === 2, "the first hinted GET must snapshot its document/version before the next remote write");
    await server.remote(legacyDoc("royal"));
    for (let i = 0; i < 8; i++) socket.update(22);
    assert.equal(server.maxGets, 1, "only one receive GET may be active");
    release(); await until(() => account.accountSyncStatus().receivedVersion === 22, "coalesced follow-up pull");
    assert.equal(settings.getSettings().accentID, "royal"); assert.equal(server.puts.length, 0, "receive never echoes a PUT");
    await advance(3_000);
    assert.equal(server.requests.at(-1).headers["if-none-match"], '"22"');
    document.visibilityState = "hidden"; document.dispatchEvent(new Event("visibilitychange"));
    const count = server.requests.length; await server.remote(legacyDoc("gold")); await advance(6_000);
    assert.equal(server.requests.length, count, "hidden page does not poll"); assert.ok(socket.closed);
    document.visibilityState = "visible"; document.dispatchEvent(new Event("visibilitychange"));
    await until(() => settings.getSettings().accentID === "gold", "foreground catch-up");
    navigator.onLine = false; window.dispatchEvent(new Event("offline"));
    await server.remote(legacyDoc("ocean")); await advance(3_000);
    navigator.onLine = true; window.dispatchEvent(new Event("online"));
    await until(() => settings.getSettings().accentID === "ocean", "online catch-up");
    const old = FakeSocket.instances.at(-1); disconnectWithSample(old, 0); const before = FakeSocket.instances.length;
    await advance(999); assert.equal(FakeSocket.instances.length, before);
    await advance(1); assert.equal(FakeSocket.instances.length, before + 1, "socket reconnect uses backoff");
    server.conditional(false); await advance(3_000);
    assert.equal(settings.getSettings().accentID, "ocean", "older 200-only server fallback works");
  });

  await t.test("socket retries jitter independently through the cap, reset on open and cancel on stop", async () => {
    await clean(); const s = makeSession(); await serverFor(s);
    await admit(vault, s, account); stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().receivedVersion === 20, "initial account pull");
    const retry = async (sample, expected) => {
      const before = FakeSocket.instances.length;
      disconnectWithSample(FakeSocket.instances.at(-1), sample);
      await advance(expected - 1);
      assert.equal(FakeSocket.instances.length, before, "retry ran early");
      await advance(1);
      assert.equal(FakeSocket.instances.length, before + 1, "retry missed its sampled deadline");
    };
    const high = 1 - Number.EPSILON;
    for (const [sample, wait] of [[0.5, 1125], [0, 1500], [high, 5000], [0.25, 7000],
      [0.75, 18000], [0, 22500], [high, 30000], [0.5, 26250]]) await retry(sample, wait);
    FakeSocket.instances.at(-1).open();
    await retry(high, 1250);
    const count = FakeSocket.instances.length;
    disconnectWithSample(FakeSocket.instances.at(-1), 0.5);
    stop(); stop = undefined;
    await advance(30_001);
    assert.equal(FakeSocket.instances.length, count);
  });

  await t.test("local settings survive an initial delayed GET and a PUT in flight, and retry without another edit", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    await admit(vault, s, account); const releaseGet = server.holdGet(); stop = account.startAccountSync();
    settings.updateSettings({ accentID: "gold" });
    assert.ok(journalsFor(s).length, "pre-hydration edit is durable immediately");
    releaseGet(); await settle(); assert.equal(settings.getSettings().accentID, "gold");
    const releasePut = server.holdPut(); server.fail(); await advance(800);
    await until(() => server.puts.length === 1, "held first PUT");
    settings.updateSettings({ accentID: "royal", background: "oled" });
    await server.remote(legacyDoc("crimson")); FakeSocket.instances.at(-1).update(server.version);
    await settle(); assert.equal(settings.getSettings().accentID, "royal", "pull cannot overwrite pending local delta");
    releasePut(); await settle(); await advance(1_000);
    await until(() => server.puts.length >= 2, "automatic failure retry");
    const doc = await server.read();
    assert.equal(doc.profileEdits.roster[0].settings.accent, "royal"); assert.equal(doc.profileEdits.roster[0].settings.oled, true);
    assert.deepEqual(doc.foreign, { preserve: true }); assert.equal(server.maxPuts, 1);
    assert.equal(journalsFor(s).length, 0, "ACK removes durable intent");
  });

  await t.test("token rotation fences a delayed receive and creates a fresh receiver on guarded publication", async () => {
    await clean(); const s = makeSession(), server = await serverFor(s), release = server.holdGet();
    await admit(vault, s, account); stop = account.startAccountSync();
    await until(() => server.requests.length === 1, "held old-token GET");
    const old = FakeSocket.instances.at(-1), releaseFresh = server.holdGet();
    s.token = "synthetic-rotated-token"; await admit(vault, s);
    release(); await settle();
    assert.equal(account.accountSyncStatus().receivedVersion, undefined, "old reader never admits its response under the new token");
    assert.equal(local.get("vortx.syncVer." + s.account.id), undefined, "old response never raises storage floor");
    releaseFresh();
    await until(() => account.accountSyncStatus().appliedVersion === 20, "fresh token reader");
    assert.ok(old.closed); assert.notEqual(FakeSocket.instances.at(-1), old);
  });

  await t.test("upgrade-required retains durable intent and stops timer, foreground and socket writes until another account binds", async () => {
    await clean(); const s = makeSession(), server = await serverFor(s);
    await admit(vault, s, account); stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().appliedVersion === 20, "initial account admitted");
    server.requireUpgrade(); settings.updateSettings({ accentID: "gold" }); await advance(800);
    assert.equal(server.puts.length, 1); assert.equal(account.accountSyncStatus().upgradeRequired, true);
    assert.ok(journalsFor(s).some(([, raw]) => JSON.parse(raw).settings.accentID === "gold"));
    await advance(60_000); window.dispatchEvent(new Event("online")); window.dispatchEvent(new Event("pageshow"));
    FakeSocket.instances.at(-1).update(server.version); settings.updateSettings({ background: "oled" }); await advance(5_000);
    assert.equal(server.puts.length, 1, "upgrade is not a retryable revision conflict");
    assert.ok(journalsFor(s).length, "new explicit edits are still durable while held");
    const other = makeSession(), nextServer = await serverFor(other); await admit(vault, other, account);
    await until(() => account.accountSyncStatus().appliedVersion === 20, "other account admitted");
    assert.equal(account.accountSyncStatus().upgradeRequired, undefined);
    settings.updateSettings({ accentID: "royal" }); await advance(800);
    assert.equal(nextServer.puts.length, 1); assert.ok(journalsFor(s).length, "old account's retained intent remains separate");
  });

  await t.test("a legacy removal ACK survives a later revision with only a stale descriptor", async () => {
    await clean();
    const s = makeSession(), url = "https://removed-on-web.test/manifest.json";
    const old = { ...legacyDoc(), addons: [{ transportUrl: url, manifest: { id: "removed-on-web" } }] };
    const server = await serverFor(s, old);
    await admit(vault, s, account); await account.hydrateFromAccount(s);
    assert.ok(store.installedUrls().includes(url));
    const slot = "vortx.sync.addonImportBoundary.v1." + canonicalJSONHashSync(s.account.id);
    server.fail();
    assert.ok(store.removeAddon(url)); await advance(350);
    await until(() => server.puts.length === 1, "failed remove candidate");
    assert.ok(journalsFor(s).length > 0);
    assert.equal(local.has(slot), false, "a failed candidate must not create an ACK history");
    await advance(1_000);
    await until(() => server.puts.length === 2 && !journalsFor(s).length, "acknowledged removal");
    assert.equal(server.requests.at(-1).method, "PUT", "no readback before the next revision");
    const accepted = server.version;
    await server.remote(old); assert.ok(server.version > accepted);
    await account.hydrateFromAccount(s);
    assert.ok(!store.installedUrls().includes(url), "an acknowledged removal cannot be undone by a stale descriptor");
    const other = makeSession();
    await serverFor(other, old); await admit(vault, other, account); await account.hydrateFromAccount(other);
    assert.ok(store.installedUrls().includes(url), "the previous owner's ACK must not filter another account");
  });

  await t.test("a legacy install ACK survives a later stale flat removal without a readback", async () => {
    await clean();
    const s = makeSession(), url = "https://reinstalled-on-web.test/manifest.json";
    const stale = { ...legacyDoc(), webAddonRemovals: [url] };
    const server = await serverFor(s, stale);
    await admit(vault, s, account); await account.hydrateFromAccount(s);
    await store.addAddon(url); await advance(350);
    await until(() => server.puts.length === 1 && !journalsFor(s).length, "acknowledged reinstall");
    assert.equal(server.requests.at(-1).method, "PUT");
    assert.ok(store.installedUrls().includes(url));
    const accepted = server.version;
    await server.remote(stale); assert.ok(server.version > accepted);
    await account.hydrateFromAccount(s);
    assert.ok(store.installedUrls().includes(url), "a flat receipt cannot prune the acknowledged reinstall");
  });

  await t.test("a conflicted legacy candidate records only the accepted winner, not the attempted action", async () => {
    await clean();
    const s = makeSession(), url = "https://resolved-on-web.test/manifest.json";
    const old = { ...legacyDoc(), addons: [{ transportUrl: url, manifest: { id: "resolved-on-web" } }] };
    const server = await serverFor(s, old);
    await admit(vault, s, account); await account.hydrateFromAccount(s);
    const release = server.holdPut();
    assert.ok(store.removeAddon(url)); await advance(350);
    await until(() => server.puts.length === 1, "held removal");
    const newer = structuredClone(old);
    newer.vortx.deletedAddonsTs = { [url]: { addedAt: now + 5000 } };
    await server.remote(newer); release();
    await until(() => server.puts.length === 2 && !journalsFor(s).length, "retry accepted");
    assert.equal(server.requests.at(-1).method, "PUT");
    await server.remote({ ...old, webAddonRemovals: [url] }); await account.hydrateFromAccount(s);
    assert.ok(store.installedUrls().includes(url), "the newer remote install won the accepted candidate");
  });

  await t.test("add-on failure retries exact descriptor/removal intent and retains edits arriving during PUT", async () => {
    await clean(); const s = makeSession(); const preserved = { transportUrl: "https://old.test/manifest.json", manifest: { id: "old" }, foreign: 7 };
    const server = await serverFor(s, { ...legacyDoc(), addons: [preserved], nativeExtension: { future: "opaque" }, providerExtension: { keep: true } });
    await admit(vault, s, account); account.applySyncDoc(legacyDoc());
    const url = "https://addons.test:443/A/../B/manifest.json?Token=AbC";
    await store.addAddon(url); store.removeAddon(preserved.transportUrl);
    const release = server.holdPut(); server.fail(); await advance(350);
    await until(() => server.puts.length === 1, "first addon PUT");
    const second = "https://addons.test:443/A/../B/manifest.json?Token=abc";
    await store.addAddon(second); release(); await settle(); await advance(1_000);
    await until(() => server.puts.length >= 2 && journalsFor(s).length === 0, "durable addon retry and follow-on edit");
    const doc = await server.read();
    assert.ok(doc.addons.some((a) => a.transportUrl === url)); assert.ok(doc.addons.some((a) => a.transportUrl === second));
    assert.ok(!doc.addons.some((a) => a.transportUrl === preserved.transportUrl));
    assert.deepEqual(doc.nativeExtension, { future: "opaque" }); assert.deepEqual(doc.providerExtension, { keep: true });
    assert.equal(server.maxPuts, 1);
  });

  await t.test("progress captures owner/overlay scopes, failed settings cannot starve it, and inherited titles are not swept", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s, { foreign: true });
    await admit(vault, s, account);
    local.set("vortx.web.cw.v1", JSON.stringify([{ id: "foreign-title", type: "movie", name: "Foreign", resumeId: "foreign-title", position: 10, duration: 100, updatedAt: now }]));
    settings.updateSettings({ accentID: "gold" }); // No main profile: settings must remain pending.
    store.recordProgress({ id: "owner-title", type: "movie", name: "Owner" }, 20, 100);
    const overlay = profiles.addProfile("Synthetic overlay", "🦊");
    const admitted = store.captureProgressAdmission();
    const { getItem, setItem } = localStorage;
    let saved = false;
    try {
      // A later storage error must not reassign an already accepted edit to Owner.
      localStorage.setItem = (key, value) => {
        setItem(key, value);
        if (key === "vortx.web.cw.v1." + overlay.id) saved = true;
      };
      localStorage.getItem = key => {
        if (saved && key === "vortx.web.activeProfile.v1") throw new Error("unreadable");
        return getItem(key);
      };
      store.recordProgress({ id: "overlay-title", type: "movie", name: "Overlay" }, 30, 100, admitted);
      assert.equal(saved, true);
    } finally {
      Object.assign(localStorage, { getItem, setItem });
    }
    await advance(1_000); const doc = await server.read();
    assert.deepEqual(doc.webProgress.owner.map((e) => e.id), ["owner-title"]);
    assert.deepEqual(doc.webProgress.byProfile[overlay.id].map((e) => e.id), ["overlay-title"]);
    assert.ok(journalsFor(s).some(([, raw]) => JSON.parse(raw).settings.accentID === "gold"), "missing-main settings remain queued");
    assert.ok(!JSON.stringify(doc).includes("foreign-title")); assert.equal(server.maxPuts, 1);
  });

  await t.test("reload/new tab recovers inactive journals but does not copy a live tab's pending snapshot", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    await admit(vault, s, account); account.applySyncDoc(legacyDoc());
    settings.updateSettings({ accentID: "gold" });
    const [key, raw] = journalsFor(s)[0], priorOwner = JSON.parse(local.get(key + ".owner"));
    assert.equal(typeof priorOwner.id, "string"); assert.ok(priorOwner.until > now, "captured journal initially belongs to a live old page");
    await account.signOut(); timers.clear(); // Retire the old page/account; its queued intent remains durable.
    const releasedRaw = local.get(key + ".owner"), released = JSON.parse(releasedRaw);
    assert.equal(local.get(key), raw, "signout preserves the exact pending journal");
    assert.equal(released.id, priorOwner.id); assert.equal(released.until, 0, "old page released, not expired or deleted");
    session.delete("vortx.web.sync-client.v1");
    const bootTime = now, reloaded = await reloadAccountGraph(s);
    assert.equal(local.get(key), raw, "boot seed/import does not rewrite pending intent");
    assert.equal(local.get(key + ".owner"), releasedRaw, "no old-graph re-adoption reclaimed the released lease");
    assert.equal(reloaded.currentSession().account.id, s.account.id);
    const claimed = JSON.parse(local.get(key + ".owner"));
    assert.notEqual(claimed.id, released.id, "the fresh graph alone claims the released journal");
    assert.equal(now, bootTime, "handoff needs no artificial expiry"); assert.equal(claimed.until, bootTime + 30_000);
    assert.equal(local.get(key), raw, "claim does not replace the captured edit");
    await advance(350); await until(() => server.puts.length === 1, "new-tab retry from retained journal");
    assert.equal((await server.read()).profileEdits.roster[0].settings.accent, "gold");
    assert.equal(local.get(key), undefined); await reloaded.signOut(); timers.clear(); account = reloaded;

    const liveKey = key + "-live";
    local.set(liveKey, raw);
    const liveOwnerRaw = JSON.stringify({ id: "another-live-page", until: now + 30_000 });
    local.set(liveKey + ".owner", liveOwnerRaw);
    await admit(vault, s, account); await advance(800);
    assert.equal(server.puts.length, 1, "live owner's old snapshot cannot be copied and replayed");
    assert.equal(local.get(liveKey), raw, "live owner's pending journal stays byte-identical");
    assert.equal(local.get(liveKey + ".owner"), liveOwnerRaw, "live ownership is neither stolen nor expired");
    local.delete(liveKey); local.delete(liveKey + ".owner");
  });

  await t.test("account switch fences delayed GET/manifest completions and keeps A's journal away from B", async () => {
    await clean(); const a = makeSession(); const first = await serverFor(a);
    await admit(vault, a, account); const releaseGet = first.holdGet(); stop = account.startAccountSync();
    settings.updateSettings({ accentID: "gold" });
    let releaseManifest;
    const pendingManifest = new Promise((r) => { releaseManifest = r; });
    globalThis.fetch = (url, init) => String(url).startsWith("https://slow.test/") ? pendingManifest : first.fetch(url, init);
    const install = store.addAddon("https://slow.test/manifest.json");
    const rejected = assert.rejects(install, /Account changed/);
    const b = makeSession(); const second = await serverFor(b, legacyDoc("ocean"));
    await admit(vault, b, account); releaseGet(); releaseManifest(json({ id: "slow", name: "Slow" }));
    await rejected; await until(() => account.accountSyncStatus().receivedVersion === 20, "account B catch-up");
    await advance(1_000);
    assert.equal(settings.getSettings().accentID, "ocean"); assert.equal(second.puts.length, 0);
    assert.ok(journalsFor(a).length); assert.equal(journalsFor(b).length, 0);
    assert.ok(!store.installedUrls().includes("https://slow.test/manifest.json"));
  });

  await t.test("native fields mark received separately from applied without causing a full-GET loop", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s, { ...legacyDoc(), nativeSync: { schemaVersion: 1, opaque: true } });
    await admit(vault, s, account); stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().receivedVersion === 20, "native encrypted document received");
    assert.deepEqual(account.accountSyncStatus(), { receivedVersion: 20, appliedVersion: undefined, projectionPending: true, unavailable: true });
    await advance(3_000); assert.equal(server.requests.at(-1).headers["if-none-match"], '"20"');
    assert.equal(server.puts.length, 0);
  });

  await t.test("manual retry reapplies the same authenticated revision after a local projection failure", async () => {
    await clean(); const s = makeSession();
    const doc = structuredClone(nativeFixture.cases[0].document);
    doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
    const server = await serverFor(s, doc);
    await admit(vault, s, account);
    const stopFailing = settings.onSettingsChange(() => { throw new Error("synthetic local projection failure"); });
    try {
      stop = account.startAccountSync();
      await until(() => account.accountSyncStatus().receivedVersion === 20, "authenticated receive");
      assert.equal(account.accountSyncStatus().unavailable, true);
      assert.equal(account.accountSyncStatus().appliedVersion, undefined);
      assert.deepEqual(store.installedUrls(), []);
    } finally { stopFailing(); }
    await advance(3_000);
    assert.equal(server.requests.at(-1).headers["if-none-match"], '"20"');
    assert.equal(account.accountSyncStatus().unavailable, true, "304 does not attest that projection applied");
    await account.retryAccountSync();
    assert.equal(server.requests.at(-1).headers["if-none-match"], undefined);
    assert.equal(account.accountSyncStatus().unavailable, undefined);
    assert.equal(account.accountSyncStatus().appliedVersion, 20);
    assert.ok(store.installedUrls().length);
    assert.equal(server.puts.length, 0, "a retrying read never authors edits");
  });

  await t.test("an unavailable read retains the original session and offers retry", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    await admit(vault, s, account);
    server.failGet();
    stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().unavailable === true, "failed first read");
    assert.equal(account.currentSession()?.token, s.token);
    await account.retryAccountSync();
    assert.equal(account.accountSyncStatus().unavailable, undefined);
    assert.equal(account.accountSyncStatus().appliedVersion, 20);
  });

  await t.test("grace-period reads remain usable while a rejected upload waits for reconnect", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    await admit(vault, s, account); stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().appliedVersion === 20, "read under grace session");
    server.requireWriteReconnect();
    settings.updateSettings({ accentID: "royal" }); await advance(800);
    await until(() => account.accountSyncStatus().reconnectRequired === true, "write authentication refused");
    assert.equal(server.puts.length, 1);
    assert.ok(journalsFor(s).length, "authenticated refusal retains the exact queued intent");
    await account.retryAccountSync();
    await advance(10_000);
    assert.equal(account.accountSyncStatus().reconnectRequired, true, "a successful read does not clear a write refusal");
    assert.equal(account.currentSession()?.token, s.token);
    assert.equal(server.puts.length, 1, "no automatic retry using the rejected token");
  });

  await t.test("a stalled mutation times out and retries its durable intent without blocking the writer", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    await admit(vault, s, account); account.applySyncDoc(legacyDoc());
    let hung = false; let aborted = false;
    globalThis.fetch = (url, init = {}) => {
      if (!hung && String(url).endsWith("/v1/backup") && (init.method ?? "GET") === "GET") {
        hung = true;
        return new Promise((_resolve, reject) => init.signal.addEventListener("abort", () => {
          aborted = true; reject(new DOMException("Synthetic timeout", "AbortError"));
        }, { once: true }));
      }
      return server.fetch(url, init);
    };
    settings.updateSettings({ accentID: "royal" }); await advance(800);
    assert.ok(hung); assert.equal(server.puts.length, 0);
    await advance(15_000); assert.ok(aborted, "mutation GET has a bounded deadline");
    assert.ok(journalsFor(s).length, "timeout never drops the queued edit");
    await advance(1_000); await until(() => server.puts.length === 1, "automatic retry after timeout");
    assert.equal((await server.read()).profileEdits.roster[0].settings.accent, "royal");
    assert.equal(journalsFor(s).length, 0);
  });

  await t.test("a resumed page retires its old snapshot after another page recovered and ACKed the journal", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    await admit(vault, s, account); account.applySyncDoc(legacyDoc());
    settings.updateSettings({ accentID: "gold" });
    const [key] = journalsFor(s)[0];
    timers.clear(); // The original page is suspended before its debounce fires.
    local.set(key + ".owner", JSON.stringify({ id: "recovering-page", until: now + 30_000 }));
    await vault.mutateSyncDoc(s, (doc) => { doc.vortx.profiles[0].settings.accent = "gold"; });
    await vault.mutateSyncDoc(s, (doc) => { doc.vortx.profiles[0].settings.accent = "royal"; });
    local.delete(key);
    local.set(key + ".owner", JSON.stringify({ id: "recovering-page", until: 0 }));
    stop = account.startAccountSync();
    await until(() => settings.getSettings().accentID === "royal", "resumed page applies the newest ACKed value");
    await advance(3_000);
    assert.equal(server.puts.length, 2, "the original gold snapshot cannot replay after ownership cleanup");
    assert.equal(journalsFor(s).length, 0);
  });

  await t.test("active fallback polling recovers a crashed page's journal when its lease expires", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    const key = `vortx.web.sync-intents.v1.${s.account.id}.synthetic-crashed-page`;
    local.set(key, JSON.stringify({ accountId: s.account.id, editedAt: now, revision: 1,
      settings: { accentID: "royal" }, addons: {}, progress: {} }));
    local.set(key + ".owner", JSON.stringify({ id: "synthetic-crashed-page", until: now + 5_000 }));
    await admit(vault, s, account); stop = account.startAccountSync(); await settle();
    await advance(3_000); assert.equal(server.puts.length, 0, "unexpired ownership is respected");
    await advance(3_350); await until(() => server.puts.length === 1, "expired orphan automatically recovered");
    assert.equal((await server.read()).profileEdits.roster[0].settings.accent, "royal");
    assert.equal(settings.getSettings().accentID, "royal"); assert.equal(local.get(key), undefined);
  });

  function episodeGrant() {
    const order = addonOrder(store.installedUrls().map(transportUrl => ({ transportUrl })), "stream");
    const scope = captureMetadataScope();
    assert.ok(scope?.() && order.current());
    return () => scope() && order.current();
  }
  await t.test("a clock-only account merge keeps the current episode grants but provider changes retire them", async () => {
    await clean();
    const s = makeSession();
    const native = structuredClone(nativeFixture.cases[0].document);
    native.nativeSync.scope = native.nativeHostPreferences.scope = `account.${s.account.id}`;
    const server = await serverFor(s, native);
    await admit(vault, s, account);
    stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().appliedVersion === 20, "native episode grant");
    const current = episodeGrant();
    const row = native.nativeSync.watches[native.nativeSync.ownerProfileId].log["tt-saved:1:2"];
    row.resume_at += 30;
    row.resume_ms = 240000;
    await server.remote(native);
    FakeSocket.instances.at(-1).update(server.version);
    await until(() => store.cwPosition("tt-saved:1:2") === 240, "owner clock advanced");
    assert.ok(current());
    window.dispatchEvent(new Event("vortx:addons-changed"));
    assert.equal(current(), false);
  });

  for (const kind of ["main", "secondary", "protected"]) {
    await t.test("a settings paint never withdraws a mounted episode during an unrelated update: " + kind, async () => {
      await clean();
      const s = makeSession(), doc = legacyDoc();
      const main = doc.vortx.profiles[0];
      main.settings.isKids = false;
      main.locked = kind === "protected";
      main.pinHash = main.locked ? "fixture-only" : "";
      doc.vortx.profiles.push({ id: "other-viewer", name: "Other", locked: false, settings: { isKids: false } });
      await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      if (kind === "secondary") profiles.setActiveProfile("other-viewer");
      const grant = store.captureProgressAdmission(undefined, true);
      const query = reloadGeneration ? "?auth-fixture=realtime-reload-" + reloadGeneration : "";
      const { upNextSettings } = await import("./upNext.ts" + query);
      const card = upNextSettings(profiles.activeProfileId());
      assert.ok(grant());
      if (kind !== "protected") assert.ok(card?.read());
      const paints = [];
      const stop = settings.onSettingsChange(() => paints.push(grant() && (!card || !!card.read())));
      try {
        doc.vortx.library = [{ id: "tt6800", type: "movie", name: "Test", t: 90, d: 3600, lastWatched: Date.now() }];
        assert.ok(account.applySyncDoc(doc));
        doc.vortx.addons = [{ transportUrl: "https://other.invalid/manifest.json" }];
        assert.ok(account.applySyncDoc(doc));
      } finally { stop(); }
      assert.ok(paints.length >= 2 && paints.every(Boolean), JSON.stringify(paints));
    });
  }
  for (const edit of ["library", "rename", "other progress", "added provider", "kids", "lost permission"]) {
    await t.test("a recovered account read checks the local episode grant after applying " + edit, async () => {
      await clean();
      const s = makeSession(), doc = legacyDoc();
      const main = doc.vortx.profiles[0];
      main.locked = false;
      main.pinHash = "";
      main.settings.isKids = false;
      if (edit === "other progress") doc.vortx.profiles.push({ ...main, id: "other", name: "Other", main: false });
      const server = await serverFor(s, doc);
      await admit(vault, s, account);
      stop = account.startAccountSync();
      await until(() => account.accountSyncStatus().appliedVersion === 20, "initial profile confirmation");
      const current = episodeGrant();
      server.failGet();
      await account.retryAccountSync();
      assert.equal(account.accountSyncStatus().unavailable, true);
      assert.ok(current(), "a transient read does not revoke the local episode");
      if (edit === "rename") main.name = "Renamed";
      if (edit === "kids") main.settings.isKids = true;
      if (edit === "lost permission") main.locked = true;
      if (edit === "library") doc.vortx.library = [{ id: "remote-library-change", type: "movie", name: "Synthetic" }];
      if (edit === "other progress") doc.webProgress = { byProfile: { other: [
        { id: "tt0200011", type: "series", name: "Synthetic", v: "tt0200011:1:2", t: 45, d: 100, lastWatched: Date.now() },
      ] } };
      const transportUrl = "https://extra.example/manifest.json";
      if (edit === "added provider") doc.vortx.addons = [{ transportUrl }];
      let changed = false;
      window.addEventListener("vortx:addons-changed", () => { changed = true; }, { once: true });
      await server.remote(doc);
      await account.retryAccountSync();
      assert.equal(account.accountSyncStatus().appliedVersion, server.version);
      assert.equal(account.accountSyncStatus().unavailable, undefined);
      assert.equal(!!current(), edit !== "kids" && edit !== "lost permission");
      if (edit === "added provider") assert.ok(store.installedUrls().includes(transportUrl));
      if (edit === "other progress" || edit === "library") assert.ok(changed);
      assert.equal(server.puts.length, 0);
    });
  }

  await t.test("an owner-library-only receive signals a live UI refresh without echoing an upload", async () => {
    await clean(); const s = makeSession(); const server = await serverFor(s);
    await admit(vault, s, account); stop = account.startAccountSync(); await settle();
    const current = episodeGrant();
    let changes = 0; const changed = () => changes++;
    window.addEventListener("vortx:addons-changed", changed);
    const doc = legacyDoc(); doc.vortx.library = [{ id: "remote-library-only", type: "movie", name: "Synced title" }];
    await server.remote(doc); FakeSocket.instances.at(-1).update(server.version);
    await until(() => changes === 1, "owner library UI refresh event");
    window.removeEventListener("vortx:addons-changed", changed);
    assert.ok(store.libraryItems().some((item) => item.id === "remote-library-only"));
    assert.ok(current(), "a library refresh leaves episode metadata and stream ownership intact");
    assert.equal(server.puts.length, 0);
  });

  await t.test("actual native export reaches live Library, Watchlist, CW, profiles and add-ons through a socket update", async () => {
    await clean(); const s = makeSession(); s.account.id = "sync-fixture";
    const initial = structuredClone(nativeFixture.cases[0].document);
    const server = await serverFor(s, initial);
    local.set("vortx.web.library.v1", JSON.stringify([{ id: "foreign-local-save", type: "movie", name: "Other account" }]));
    await admit(vault, s, account); stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().appliedVersion === 20, "compatible native projection applied");
    assert.equal(account.accountSyncStatus().projectionPending, false);
    assert.deepEqual(store.nativeWatchlistItems().map((item) => item.id), ["tt-watchlist"]);
    assert.deepEqual(store.nativeLibraryItems().map((item) => item.id), ["tt-saved"]);
    assert.deepEqual(store.continueWatching().map((item) => [item.id, item.resumeId, item.position, item.duration, item.updatedAt]),
      [["tt-saved", "tt-saved:1:2", 120, 1200, 1791497839000]], "milliseconds/playhead and seconds/activity are converted exactly once");
    assert.equal(store.cwPosition("tt-saved:1:2"), 120);
    assert.deepEqual(store.browserLibraryItems(), [], "inherited local saves are not another account's native Library");
    const host = { innerHTML: "" }; renderLibrary(host);
    assert.match(host.innerHTML, /Account Watchlist/); assert.match(host.innerHTML, /Account Library/);
    assert.match(host.innerHTML, /Saved in this browser/); assert.ok(!host.innerHTML.includes("foreign-local-save"));
    const owner = initial.nativeSync.ownerProfileId;
    const updated = structuredClone(nativeFixture.cases[1].document);
    updated.nativeSync.libraries[owner] = { records: {}, order: { ids: [], updatedAt: 2000000000 } };
    updated.nativeSync.watches[owner].log["tt-saved:1:2"].removed_at = 2000000000;
    updated.nativeHostPreferences.profiles[owner].fields["watchlist.movie.dHQtd2F0Y2hsaXN0"].value = null;
    updated.nativeHostPreferences.profiles[owner].fields["watchlist.movie.dHQtd2F0Y2hsaXN0"].clock++;
    updated.vortx = { profiles: [{ id: "stale-profile", name: "Stale profile" }], library: [{ id: "stale-legacy-title", type: "movie", name: "Stale" }] };
    await server.remote(updated); FakeSocket.instances.at(-1).update(server.version);
    await until(() => account.accountSyncStatus().appliedVersion === 21, "native update applies immediately");
    assert.deepEqual(store.nativeLibraryItems(), []); assert.deepEqual(store.nativeWatchlistItems(), []); assert.deepEqual(store.continueWatching(), []);
    assert.ok(profiles.profiles().some((profile) => profile.name === "Renamed on Android"));
    assert.ok(!profiles.profiles().some((profile) => profile.id === "stale-profile"));
    assert.ok(!store.installedUrls().includes("https://fixture.invalid/one/manifest.json"));
    assert.equal(server.puts.length, 0, "native read-down never edits native/legacy channels or echoes upload");
  });

  await t.test("native own-account rebinding fences queued progress, delayed manifests, local saves and account switch", async () => {
    await clean(); const s = makeSession(); s.account.id = "website-own-slot-fixture";
    const ownA = nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("03-own-A"));
    const ownB = nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("04-own-B"));
    const server = await serverFor(s, structuredClone(ownA.document));
    await admit(vault, s, account); account.applySyncDoc(ownA.document);
    const viewer = ownA.playback.profileId.toUpperCase(); profiles.setActiveProfile(viewer);
    assert.deepEqual(store.nativeLibraryItems().map((row) => row.id), ["tt-own-a-only"]);
    store.toggleLibrary({ id: "own-a-browser-save", type: "movie", name: "A browser save" });
    store.recordProgress({ id: "own-a-edited", type: "movie", name: "A dirty edit" }, 20, 100);
    assert.ok(store.continueWatching().some((row) => row.id === "own-a-edited"));
    const fetch = globalThis.fetch; let release; const manifest = new Promise((resolve) => { release = resolve; });
    globalThis.fetch = (url, init) => String(url).startsWith("https://slow-native.test/") ? manifest : fetch(url, init);
    const install = store.addAddon("https://slow-native.test/manifest.json");
    await server.remote(structuredClone(ownB.document)); account.applySyncDoc(ownB.document);
    assert.deepEqual(store.nativeLibraryItems().map((row) => row.id), ["tt-own-b-only"]);
    assert.deepEqual(store.browserLibraryItems(), []); assert.ok(!store.continueWatching().some((row) => row.id === "own-a-edited"));
    release(json({ id: "slow-native", name: "Slow", version: "1", resources: [], types: [], catalogs: [] }));
    await assert.rejects(install, /Account changed/);
    await advance(1_000); assert.equal(server.puts.length, 0, "A's dirty progress is not written into B's active account slot");
    assert.ok(journalsFor(s).some(([, raw]) => raw.includes("own-a-edited")), "unacknowledged original-slot intent stays durable");
    const other = makeSession(); await admit(vault, other, account);
    assert.equal(store.hasNativeAccountProjection(), false); assert.ok(!store.libraryItems().some((row) => row.id === "tt-own-b-only"));
  });

  await t.test("native-valid zero resume remains visible, and protected native profiles cannot activate browser resources", async () => {
    await clean(); const sample = nativeFixture.edgeCases.find((sample) => sample.source.startsWith("01-zero"));
    const s = makeSession(); s.account.id = sample.document.nativeSync.scope.replace(/^account\./, "");
    await admit(vault, s, account); account.applySyncDoc(sample.document);
    assert.equal(store.continueWatching().length, 1); assert.equal(store.continueWatching()[0].position, 0);
    const document = structuredClone(sample.document), owner = document.nativeSync.ownerProfileId;
    document.nativeSync.profiles[owner].profile.pin = "synthetic-pin";
    account.applySyncDoc(document);
    assert.deepEqual(store.continueWatching(), []); assert.deepEqual(store.nativeLibraryItems(), []); assert.deepEqual(store.installedUrls(), []);
  });

  await t.test("native settings/add-on/progress intent survives missing carrier while independent metadata keys ACK", async () => {
    await clean(); const s = makeSession();
    const doc = structuredClone(nativeFixture.cases[0].document);
    doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
    doc.vortx = legacyDoc().vortx; // A retained historical main is not native settings authority.
    doc.nativeProviderCredentials = { schemaVersion: 1, scope: `account.${s.account.id}`, fields: {} };
    const server = await serverFor(s, doc);
    await admit(vault, s, account); account.applySyncDoc(doc);
    settings.updateSettings({ accentID: "royal", tmdbKey: "synthetic-metadata-key" });
    await store.addAddon("https://native-held.test/manifest.json");
    store.recordProgress({ id: "native-held-progress", type: "movie", name: "Native browser progress" }, 20, 100);
    await advance(1_000); await until(() => server.puts.length === 2, "profile event publication and independent metadata ACK");
    assert.equal(server.puts.length, 2, "profile publication is not a native receipt; metadata ACK is independent");
    const accepted = await server.read();
    assert.equal(accepted.apiKeys.tmdb, "synthetic-metadata-key");
    assert.deepEqual(accepted.nativeSync, doc.nativeSync); assert.deepEqual(accepted.nativeHostPreferences, doc.nativeHostPreferences);
    assert.equal(accepted.nativeProviderCredentials.scope, doc.nativeProviderCredentials.scope);
    assert.equal(accepted.nativeProviderCredentials.fields.tmdb.value, accepted.apiKeys.tmdb);
    assert.equal(accepted.apiKeys.metadata.tmdb, accepted.apiKeys.tmdb);
    assert.equal(accepted.profileEdits, undefined);
    assert.equal(accepted.webProgress, undefined);
    assert.equal(accepted.profileEditEvents.events[0].roster[0].settings.accent, "royal");
    assert.ok(journalsFor(s).some(([, raw]) => raw.includes("native-held-progress") && raw.includes("native-held.test") && raw.includes("royal")));
    const missing = { ...legacyDoc(), foreign: { preserve: true } };
    await server.remote(missing); await advance(3_000);
    assert.equal(server.puts.length, 2, "binding-captured edits cannot fall through to a missing native carrier");
    assert.ok(journalsFor(s).length);
    await account.signOut(); timers.clear(); await admit(vault, s, account); account.applySyncDoc(doc);
    assert.equal(settings.getSettings().accentID, "royal", "native dirty settings survive account re-adoption");
    await advance(1_000); assert.equal(server.puts.length, 2); assert.ok(journalsFor(s).length);
  });

  await t.test("pre-hydration unbound browser progress cannot be attributed or ACKed by a native carrier", async () => {
    await clean(); const s = makeSession();
    const doc = structuredClone(nativeFixture.cases[0].document);
    doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
    const server = await serverFor(s, doc);
    await admit(vault, s, account);
    store.recordProgress({ id: "unbound-before-first-pull", type: "movie", name: "Unbound" }, 20, 100);
    account.applySyncDoc(doc); await advance(1_000);
    assert.equal(server.puts.length, 0);
    assert.ok(journalsFor(s).some(([, raw]) => raw.includes("unbound-before-first-pull")));
    assert.ok(!store.continueWatching().some((row) => row.id === "unbound-before-first-pull"));
  });

  await t.test("native equal removal/resume clock retains the CABI-accepted CW row in the real browser store", async () => {
    await clean(); const doc = structuredClone(nativeFixture.edgeCases.find((sample) => sample.source.startsWith("01-zero")).document);
    const s = makeSession(); s.account.id = doc.nativeSync.scope.replace(/^account\./, "");
    const owner = doc.nativeSync.ownerProfileId, state = Object.values(doc.nativeSync.watches[owner].log)[0];
    Object.assign(state, { resume_at: 100, removed_at: 100, resume_ms: 1, watched_at: 0, reset_at: 0 });
    await admit(vault, s, account); account.applySyncDoc(doc);
    assert.equal(store.continueWatching().length, 1); assert.equal(store.continueWatching()[0].position, .001);
    store.clearProgress(store.continueWatching()[0].id); assert.deepEqual(store.continueWatching(), [], "explicit browser removal is a separate pending overlay");
  });

  await t.test("real player progress listeners retain start-time admission across own-slot and account changes", async () => {
    await clean(); const ownA = nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("03-own-A"));
    const ownB = nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("04-own-B"));
    const s = makeSession(); s.account.id = "website-own-slot-fixture";
    const server = await serverFor(s, ownA.document); await admit(vault, s, account); account.applySyncDoc(ownA.document);
    profiles.setActiveProfile(ownA.playback.profileId.toUpperCase());
    const video = Object.assign(new EventTarget(), { currentTime: 20, duration: 100 });
    player.__playerTestHooks.wireProgress(video, { id: "playing-under-A", type: "movie", name: "A movie" }, store.captureProgressAdmission());
    video.dispatchEvent(new Event("timeupdate"));
    assert.ok(store.continueWatching().some((row) => row.id === "playing-under-A"));
    await server.remote(ownB.document); account.applySyncDoc(ownB.document); await advance(5_001);
    video.currentTime = 35; video.dispatchEvent(new Event("timeupdate")); video.dispatchEvent(new Event("ended"));
    assert.ok(!store.continueWatching().some((row) => row.id === "playing-under-A"));
    const [journal] = journalsFor(s).map(([, raw]) => JSON.parse(raw));
    assert.equal(Object.values(journal.progress).flatMap((intent) => intent.entries).find((row) => row.id === "playing-under-A").t, 20);
    assert.equal(server.puts.length, 0);
    const other = makeSession(); await admit(vault, other, account); await advance(5_001);
    video.dispatchEvent(new Event("timeupdate")); video.dispatchEvent(new Event("ended"));
    assert.equal(journalsFor(other).length, 0); assert.ok(!store.continueWatching().some((row) => row.id === "playing-under-A"));
  });

  await t.test("native look intent stays durable in its exact profile and binding, never in inherited local roster", async () => {
    await clean(); const ownA = nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("03-own-A"));
    const ownB = nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("04-own-B"));
    const s = makeSession(); s.account.id = "website-own-slot-fixture"; await serverFor(s, ownA.document);
    await admit(vault, s, account); account.applySyncDoc(ownA.document);
    const viewer = ownA.playback.profileId.toUpperCase(); profiles.setActiveProfile(viewer);
    const originalRoster = local.get("vortx.web.profiles.v1");
    settings.updateSettings({ accentID: "crimson", audioLang: "fr" });
    account.applySyncDoc(ownA.document); assert.equal(settings.getSettings().accentID, "crimson");
    assert.equal(settings.getSettings().audioLang, "fr");
    account.applySyncDoc(ownB.document); assert.notEqual(settings.getSettings().accentID, "crimson");
    assert.notEqual(settings.getSettings().audioLang, "fr");
    await account.signOut(); timers.clear(); await admit(vault, s, account); account.applySyncDoc(ownA.document); profiles.setActiveProfile(viewer);
    assert.equal(settings.getSettings().accentID, "crimson"); assert.equal(settings.getSettings().audioLang, "fr");
    assert.equal(local.get("vortx.web.profiles.v1"), originalRoster);
    const roster = JSON.stringify(profiles.profiles());
    assert.throws(() => profiles.addProfile("Unsafe local-only native profile", "🦊"));
    profiles.updateProfileMeta(viewer, { name: "Unsafe rename" }); profiles.deleteProfile(viewer);
    assert.equal(JSON.stringify(profiles.profiles()), roster);
  });

  await t.test("public host settings project supported values without echo and malformed carriers quarantine native resources", async () => {
    await clean(); const s = makeSession(), doc = structuredClone(nativeFixture.cases[0].document);
    doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
    const owner = doc.nativeSync.ownerProfileId, fields = doc.nativeHostPreferences.profiles[owner].fields;
    const actor = fields.avatar.actor;
    fields.playback = { clock: 3, actor, value: { audioLang: "fr", subtitleLang: "en", forcedPolicy: "off", useAddonOrder: true, sourceTypeOrder: ["direct", "debrid"] } };
    doc.nativeHostPreferences.globals.fields = {
      "stremiox.autoplayTrailers": { clock: 4, actor, value: false },
      "stremiox.directLinksOnly": { clock: 5, actor, value: true },
      "stremiox.performanceMode": { clock: 6, actor, value: "reduced" },
    };
    const server = await serverFor(s, doc); await admit(vault, s, account); assert.equal(account.applySyncDoc(doc), true, "known supported host projection applies");
    profiles.setActiveProfile(owner); // A prior synthetic session's remembered child is not this assertion target.
    const applied = settings.getSettings();
    assert.deepEqual([applied.accentID, applied.background, applied.textScale], ["ember", "warm", 1]);
    assert.deepEqual([applied.audioLang, applied.subtitleLang, applied.subtitlesMode, applied.useAddonOrder, applied.sourceOrder], ["fr", "en", "off", true, ["direct", "debrid"]]);
    assert.deepEqual([applied.autoplayTrailers, applied.directLinksOnly, applied.performance], [false, true, "reduced"]);
    await advance(1_000); assert.equal(server.puts.length, 0); assert.equal(journalsFor(s).length, 0);
    assert.ok(store.continueWatching().length);
    const malformed = structuredClone(doc); malformed.nativeSync.profiles[owner].profile.parental.kids = "invalid";
    assert.equal(account.applySyncDoc(malformed), false);
    assert.deepEqual(store.continueWatching(), []); assert.deepEqual(store.nativeLibraryItems(), []);
    assert.deepEqual(store.browserLibraryItems(), []); assert.deepEqual(store.installedUrls(), []);
    assert.throws(() => profiles.addProfile("Not a native profile", "🦊"));
    account.applySyncDoc(doc); assert.ok(store.continueWatching().length, "compatible native receive exits quarantine");
    doc.nativeSync.profiles[owner].profile.settings.disabledAddons = ["https://fixture.invalid/one/manifest.json"];
    account.applySyncDoc(doc); assert.ok(!store.installedUrls().includes("https://fixture.invalid/one/manifest.json"));
  });

  await t.test("non-look native settings preserve A and B deltas through metadata edits and reload", async () => {
    await clean(); const s = makeSession();
    // Derived from actual schema-4 active-slot exports. Only target placement is changed; no
    // native clocks are invented or written by the browser under test.
    const ownerSlot = (sample) => {
      const doc = structuredClone(sample.document), owner = doc.nativeSync.ownerProfileId, viewer = sample.playback.profileId;
      doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
      doc.nativeSync.profiles[owner].profile.account = structuredClone(doc.nativeSync.profiles[viewer].profile.account);
      doc.nativeSync.accountSlots[owner] = structuredClone(doc.nativeSync.accountSlots[viewer]);
      return doc;
    };
    const a = ownerSlot(nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("03-own-A")));
    const b = ownerSlot(nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("04-own-B")));
    const server = await serverFor(s, a); await admit(vault, s, account); assert.equal(account.applySyncDoc(a), true);
    const owner = a.nativeSync.ownerProfileId; profiles.setActiveProfile(owner);
    const orderA = ["torrent", "direct"], orderB = ["usenet", "debrid"];
    settings.updateSettings({ sourceOrder: orderA });
    await server.remote(b); account.applySyncDoc(b);
    settings.updateSettings({ tmdbKey: "synthetic-independent-metadata" });
    const pendingA = JSON.parse(journalsFor(s).at(-1)[1]);
    assert.deepEqual(pendingA.settings.sourceOrder, orderA, "unrelated B edit never copies B's live default over A's pending value");
    settings.updateSettings({ sourceOrder: orderB });
    const queued = JSON.parse(journalsFor(s).at(-1)[1]);
    assert.deepEqual(queued.settings.sourceOrder, orderB);
    assert.ok(Object.values(queued.retainedNativeSettings).some((delta) => JSON.stringify(delta.sourceOrder) === JSON.stringify(orderA)));
    account.applySyncDoc(a); assert.deepEqual(settings.getSettings().sourceOrder, orderA);
    account.applySyncDoc(b); assert.deepEqual(settings.getSettings().sourceOrder, orderB);
    await account.signOut(); timers.clear(); await admit(vault, s, account); account.applySyncDoc(a); profiles.setActiveProfile(owner);
    assert.deepEqual(settings.getSettings().sourceOrder, orderA, "retained A delta survives journal restore");
    account.applySyncDoc(b); assert.deepEqual(settings.getSettings().sourceOrder, orderB, "newest B delta survives journal restore");
  });

  const hostDoc = (s) => {
    const doc = structuredClone(nativeFixture.cases[0].document);
    doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
    doc.nativeProviderCredentials = { future: "synthetic opaque credentials carrier" };
    doc.futureCarrier = { unknown: ["retain", 7] };
    return doc;
  };
  const startNative = async (s, doc) => {
    const server = await serverFor(s, doc);
    await admit(vault, s, account); stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().appliedVersion === 20, "native host document loaded");
    profiles.setActiveProfile(doc.nativeSync.ownerProfileId);
    return server;
  };
  const hostJournal = (s) => journalsFor(s).flatMap(([, raw]) => Object.values(JSON.parse(raw).host ?? {}));
  const advanceToHostAck = async (s, server, ms, expectedPuts) => {
    // The fake clock starts the write. Only the authenticated readback clears the journal.
    server.delayNextPut(125);
    await advance(ms);
    await until(() => server.puts.length === expectedPuts && hostJournal(s).length === 0,
      `host PUT ${expectedPuts} acknowledged`);
  };
  const profileJournal = (s) => journalsFor(s).flatMap(([, raw]) => Object.values(JSON.parse(raw).profile ?? {}));
  const fullPlayback = { audioLang: "en", subtitleLang: "hi", forcedPolicy: "always", subFont: "modern", subSize: "m", subColor: "white", subBackground: "outline",
    subBrightness: "100", preferKeywords: "retained-preference", futurePlayback: { opaque: true } };
  const playbackDoc = (s) => {
    const doc = hostDoc(s), owner = doc.nativeSync.ownerProfileId;
    doc.nativeHostPreferences.profiles[owner].fields.playback = { clock: 10, actor: "11111111-1111-4111-8111-111111111111", value: structuredClone(fullPlayback) };
    return doc;
  };

  await t.test("full native playback register carries keyword/filter controls and preserves authenticated unmodeled siblings", async () => {
    await clean(); const s = makeSession(), doc = playbackDoc(s), server = await startNative(s, doc);
    settings.updateSettings({ hideWords: "cam,screener", requireWords: "dual", sourceOrder: ["torrent", "debrid"], safetyFilter: "strict", subtitleScale: 1.2 });
    assert.equal(hostJournal(s).filter((edit) => "playback" in edit.intent.fields).length, 1);
    await advance(900);
    const accepted = await server.read(), value = accepted.nativeHostPreferences.profiles[doc.nativeSync.ownerProfileId].fields.playback.value;
    assert.equal(value.excludeKeywords, "cam,screener"); assert.equal(value.includeKeywords, "dual"); assert.equal(value.safetyMode, "strict");
    assert.deepEqual(value.sourceTypeOrder, ["torrent", "debrid"]); assert.equal(value.subSizeScale, 1.2);
    for (const [key, expected] of Object.entries(fullPlayback)) assert.deepEqual(value[key], expected);
    assert.deepEqual(accepted.nativeSync, doc.nativeSync); assert.equal(accepted.profileEdits, undefined);
    assert.equal(hostJournal(s).length, 0); assert.equal(journalsFor(s).length, 0);
    assert.equal(settings.getSettings().hideWords, "cam,screener"); assert.equal(server.puts.length, 1);
  });

  await t.test("lost playback PUT response and definite stale rejection retain full-register identity and fresh siblings", async () => {
    await clean(); const s = makeSession(), doc = playbackDoc(s), server = await startNative(s, doc), owner = doc.nativeSync.ownerProfileId;
    server.losePutResponse(); settings.updateSettings({ hideWords: "first" }); await advance(900);
    const planned = structuredClone(hostJournal(s)[0].intent.registers);
    await advance(1200); assert.equal(hostJournal(s).length, 0); assert.equal(server.puts.length, 1);
    assert.deepEqual((await server.read()).nativeHostPreferences.profiles[owner].fields.playback, planned.playback);
    settings.updateSettings({ requireWords: "second" }); const release = server.holdPut();
    const advanceWrite = advance(900); await until(() => server.puts.length === 2, "held playback write");
    const peer = await server.read(); peer.nativeHostPreferences.profiles[owner].fields.playback = { clock: 900,
      actor: "ffffffff-ffff-ffff-ffff-ffffffffffff", value: { ...peer.nativeHostPreferences.profiles[owner].fields.playback.value, subBrightness: "85", peerOnly: "preserve" } };
    await server.remote(peer); release(); await advanceWrite;
    const value = (await server.read()).nativeHostPreferences.profiles[owner].fields.playback.value;
    assert.equal(value.includeKeywords, "second"); assert.equal(value.excludeKeywords, "first"); assert.equal(value.subBrightness, "85"); assert.equal(value.peerOnly, "preserve");
    assert.equal(hostJournal(s).length, 0); assert.equal(server.puts.length, 3);
  });

  await t.test("a verified legacy profile accepts all three badge fields beside its accent", async () => {
    await clean();
    const s = makeSession(), server = await serverFor(s, legacyDoc("ocean"));
    await admit(vault, s, account);
    stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().appliedVersion === 20, "legacy profile loaded");
    const chosen = { "vortx.streams.badgeStyle": "tinted", "vortx.streams.badgeStyleChooserSeen": true,
      "vortx.streams.badgeTints": '{"range":"#456789"}' };
    settings.updateSettings(chosen);
    await advance(900);
    const saved = (await server.read()).profileEdits.roster[0].settings;
    assert.deepEqual(saved, { ...legacyDoc("ocean").vortx.profiles[0].settings, ...chosen });
    assert.equal(journalsFor(s).length, 0);
  });

  await t.test("badge choices never enter native events, including before the first profile projection", async () => {
    await clean();
    const s = makeSession(), doc = playbackDoc(s), server = await serverFor(s, doc);
    await admit(vault, s, account);
    const chosen = { "vortx.streams.badgeStyle": "plain", "vortx.streams.badgeStyleChooserSeen": true };
    settings.updateSettings(chosen);
    assert.equal(journalsFor(s).length, 0, "an unbound badge choice cannot poison the native sync journal");
    stop = account.startAccountSync();
    await until(() => account.accountSyncStatus().appliedVersion === 20, "native profile loaded");
    profiles.setActiveProfile(doc.nativeSync.ownerProfileId);
    settings.updateSettings({ ...chosen, "vortx.streams.badgeTints": '{"audio":"#223344"}' });
    await advance(900);
    assert.equal(server.puts.length, 0);
    assert.equal(journalsFor(s).length, 0);
    settings.updateSettings({ accentID: "royal" });
    await advance(900);
    assert.deepEqual((await server.read()).profileEditEvents.events[0].roster[0].settings, { accent: "royal" });
  });

  await t.test("six-field native look event remains pending after publication and retires only exact paired native receipt", async () => {
    await clean(); const s = makeSession(), doc = playbackDoc(s), server = await startNative(s, doc), owner = doc.nativeSync.ownerProfileId;
    settings.updateSettings({ accentID: "royal", background: "oled", textScale: 1.15, audioLang: "fr", subtitleLang: "es", subtitlesMode: "off" });
    assert.equal(profileJournal(s).length, 1); await advance(900);
    const published = await server.read(), event = published.profileEditEvents.events[0];
    assert.deepEqual(event.roster[0].settings, { accent: "royal", oled: true, textScale: 1.15, playback: { audioLang: "fr", subtitleLang: "es", forced: "off" } });
    assert.equal(profileJournal(s).length, 1, "encrypted PUT alone never ACKs native semantics");
    await advance(3100); assert.equal(server.puts.length, 1, "already-published pending event never echoes another PUT");
    const fingerprint = profileEditEventFingerprintSync(event, { scope: published.nativeSync.scope, ownerProfileId: owner });
    published.nativeSync.legacyProfileEditReceipts = { [fingerprint]: { schemaVersion: 1, eventId: "different-event", source: { fingerprint } } };
    await server.remote(published); await advance(3100); assert.equal(profileJournal(s).length, 1, "mismatched receipt cannot retire intent");
    const accepted = await server.read();
    accepted.nativeSync.legacyProfileEditReceipts[fingerprint] = { schemaVersion: 1, eventId: event.eventId, source: { fingerprint, editedAtMs: event.editedAt, observedNativeClock: event.observedNativeClock } };
    Object.assign(accepted.nativeSync.profiles[owner].profile.settings, { accent: "royal", oled: true, textScale: 1150 });
    accepted.nativeHostPreferences.profiles[owner].fields.playback = { clock: event.observedHostClock + 1, actor: event.eventId,
      value: { ...fullPlayback, audioLang: "fr", subtitleLang: "es", forcedPolicy: "off" } };
    await server.remote(accepted); await advance(7000);
    assert.equal(profileJournal(s).length, 0); assert.equal(journalsFor(s).length, 0); assert.equal(server.puts.length, 1);
    assert.equal(settings.getSettings().accentID, "royal"); assert.equal(settings.getSettings().audioLang, "fr");
    assert.ok(![...local.keys()].some((key) => key.includes(".look-intent.") && key.includes(encodeURIComponent(`account.${s.account.id}`))));
  });

  await t.test("published native look survives lost response and reload with immutable event bytes, not new IDs", async () => {
    await clean(); const s = makeSession(), doc = playbackDoc(s), server = await startNative(s, doc);
    server.losePutResponse(); settings.updateSettings({ accentID: "ocean" }); await advance(900);
    const planned = structuredClone(profileJournal(s)[0].intent.event); assert.ok(planned);
    stop(); stop = undefined; await account.signOut(); timers.clear();
    account = await reloadAccountGraph(); await admit(vault, s, account); stop = account.startAccountSync(); await advance(4000);
    assert.deepEqual(profileJournal(s)[0].intent.event, planned);
    assert.equal((await server.read()).profileEditEvents.events.length, 1); assert.equal(server.puts.length, 1);
    assert.ok(journalsFor(s).length);
  });

  await t.test("exact profile receipt retires matching retained migration values but preserves newer values and another binding", async () => {
    await clean(); const s = makeSession(), doc = playbackDoc(s), server = await startNative(s, doc), owner = doc.nativeSync.ownerProfileId;
    settings.updateSettings({ accentID: "royal", audioLang: "fr" }); await advance(900);
    const edit = profileJournal(s)[0], target = `${owner}|${edit.intent.target.binding}`;
    const otherBinding = `${owner}|${JSON.stringify({ account: { kind: "own", value: "0123456789abcdef01234567" }, revision: 1, transactionId: null })}`;
    const [journalKey, raw] = journalsFor(s).at(-1), journal = JSON.parse(raw);
    journal.retainedNativeSettings = { [target]: { accentID: "royal", audioLang: "newer-language" }, [otherBinding]: { accentID: "ember" } };
    stop(); stop = undefined; await account.signOut(); timers.clear();
    local.set(journalKey, JSON.stringify(journal));
    account = await reloadAccountGraph(); await admit(vault, s, account); stop = account.startAccountSync(); await advance(1000);
    assert.equal(profileJournal(s)[0].intent.event.eventId, edit.intent.event.eventId, "reload restores the exact originally published event");
    const accepted = await server.read(), event = accepted.profileEditEvents.events[0];
    const fingerprint = profileEditEventFingerprintSync(event, { scope: accepted.nativeSync.scope, ownerProfileId: owner });
    accepted.nativeSync.legacyProfileEditReceipts = { [fingerprint]: { schemaVersion: 1, eventId: event.eventId,
      source: { fingerprint, editedAtMs: event.editedAt, observedNativeClock: event.observedNativeClock } } };
    accepted.nativeSync.profiles[owner].profile.settings.accent = "royal";
    accepted.nativeHostPreferences.profiles[owner].fields.playback = { clock: event.observedHostClock + 1, actor: event.eventId, value: { ...fullPlayback, audioLang: "fr" } };
    await server.remote(accepted); await advance(7000);
    const retained = JSON.parse(journalsFor(s).at(-1)[1]).retainedNativeSettings;
    const pending = profileJournal(s);
    assert.ok(pending.every((entry) => entry.intent.event?.eventId !== event.eventId), "accepted historical edit cannot remain queued");
    assert.deepEqual(pending[0]?.look, { audioLang: "newer-language" }, "newer same-binding explicit migration value remains an independent pending intent");
    assert.deepEqual(retained[target], { audioLang: "newer-language" });
    assert.deepEqual(retained[otherBinding], { accentID: "ember" }); assert.equal(settings.getSettings().audioLang, "newer-language");
    const remainingLook = [...local.entries()].filter(([key]) => key.includes(".look-intent.") && key.includes(encodeURIComponent(`account.${s.account.id}`)));
    assert.deepEqual(remainingLook.map(([, raw]) => JSON.parse(raw)), [{ audioLang: "newer-language" }]);
  });

  await t.test("published language event is not deadlocked by a later keyword register intent", async () => {
    await clean(); const s = makeSession(), doc = playbackDoc(s), server = await startNative(s, doc), owner = doc.nativeSync.ownerProfileId;
    settings.updateSettings({ audioLang: "fr" }); await advance(900);
    const published = await server.read(), event = published.profileEditEvents.events[0];
    settings.updateSettings({ hideWords: "cam" }); await advance(900);
    assert.equal(server.puts.length, 1); assert.equal(hostJournal(s).length, 1); assert.equal(profileJournal(s).length, 1);
    const fingerprint = profileEditEventFingerprintSync(event, { scope: published.nativeSync.scope, ownerProfileId: owner });
    published.nativeSync.legacyProfileEditReceipts = { [fingerprint]: { schemaVersion: 1, eventId: event.eventId,
      source: { fingerprint, editedAtMs: event.editedAt, observedNativeClock: event.observedNativeClock } } };
    published.nativeHostPreferences.profiles[owner].fields.playback = { clock: event.observedHostClock + 1, actor: event.eventId, value: { ...fullPlayback, audioLang: "fr" } };
    await server.remote(published); await advance(7000);
    const final = (await server.read()).nativeHostPreferences.profiles[owner].fields.playback.value;
    assert.equal(final.audioLang, "fr"); assert.equal(final.excludeKeywords, "cam");
    assert.equal(profileJournal(s).length, 0); assert.equal(hostJournal(s).length, 0); assert.equal(server.puts.length, 2);
  });

  await t.test("restored immutable plans fail closed for unintended profile mutations and malformed full native DTOs", async () => {
    await clean(); const s = makeSession(), doc = playbackDoc(s), owner = doc.nativeSync.ownerProfileId;
    const view = projectNativeSync(doc, `account.${s.account.id}`), profile = view.profiles.find((row) => row.id === owner);
    const target = { scope: view.scope, ownerProfileId: owner, profileId: owner, binding: profile.binding };
    const actor = "22222222-2222-4222-8222-222222222222";
    const host = createHostIntent(target, { playback: { excludeKeywords: "cam" } }, false, actor);
    applyHostIntent(structuredClone(doc), host, 0);
    for (const [field, value] of [["useAddonOrder", "bad"], ["maxResolution", 2147483648], ["sourceTypeOrder", ["direct", 1]]]) {
      const invalid = structuredClone(host), candidate = structuredClone(doc); invalid.registers.playback.value[field] = value;
      assert.throws(() => applyHostIntent(candidate, invalid, 0)); assert.deepEqual(candidate, doc);
    }
    const look = createProfileIntent(target, { accent: "royal", playback: { audioLang: "fr" } });
    await applyProfileIntent(structuredClone(doc), look);
    for (const corrupt of [(event) => { event.roster[0].deleted = true; }, (event) => { event.roster[0].name = "Injected"; },
      (event) => { event.libraryAdds = []; }, (event) => { event.hostBases[owner].playback.extra = true; }]) {
      const invalid = structuredClone(look), candidate = structuredClone(doc); corrupt(invalid.event);
      await assert.rejects(applyProfileIntent(candidate, invalid)); assert.deepEqual(candidate, doc);
    }
    const addon = { target, mutations: [{ url: "https://planned-addon.test/manifest.json", added: true, descriptor: { transportUrl: "https://planned-addon.test/manifest.json", name: "Synthetic", manifest: { id: "synthetic", name: "Synthetic", version: "1.0.0", types: [], catalogs: [], resources: [] } } }] };
    applyAddonEventIntent(structuredClone(doc), addon);
    for (const corrupt of [(event) => { event.counter = 1; }, (event) => { event.counter = ["1"]; }, (event) => { event.eventId = [event.eventId]; },
      (event) => { event.observed = {}; }, (event) => { event.observed.order.updatedAt = "1"; }, (event) => { event.mutations[0].extra = true; },
      (event) => { event.mutations[0].addon.flags.official = true; }]) {
      const invalid = structuredClone(addon), candidate = structuredClone(doc); corrupt(invalid.event);
      assert.throws(() => applyAddonEventIntent(candidate, invalid)); assert.deepEqual(candidate, doc);
    }
    const remove = { target, mutations: [{ url: "https://planned-addon.test/manifest.json", added: false }] };
    applyAddonEventIntent(structuredClone(doc), remove); remove.event.mutations[0].addon = {};
    assert.throws(() => applyAddonEventIntent(structuredClone(doc), remove));
    for (const extension of [{ token: "synthetic" }, { apiKey: "synthetic" }, { extension: { password: "synthetic" } }]) {
      const invalid = structuredClone(addon), candidate = structuredClone(doc); delete invalid.event;
      Object.assign(invalid.mutations[0].descriptor.manifest, extension);
      assert.throws(() => applyAddonEventIntent(candidate, invalid)); assert.deepEqual(candidate, doc);
    }
    const considered = structuredClone(doc); applyAddonEventIntent(considered, addon);
    const event = addon.event, fingerprint = canonicalJSONHashSync(event, "vortx.website-addon.v1\n");
    considered.nativeSync.websiteAddonReceipts = { [event.eventId]: { schemaVersion: 1, eventId: event.eventId, counter: event.counter,
      fingerprint, scope: event.scope, ownerProfileId: event.ownerProfileId, profileId: event.profileId, expectedBinding: event.expectedBinding } };
    const second = structuredClone(addon); delete second.event; second.mutations[0].url = second.mutations[0].descriptor.transportUrl = "https://second-addon.test/manifest.json";
    applyAddonEventIntent(considered, second);
    assert.deepEqual(considered.webAddonEdits.events.map((entry) => entry.eventId), [event.eventId, second.event.eventId], "a receipt without install materialization cannot compact the first source");
    const newer = createProfileIntent(target, { accent: "ocean" }), published = structuredClone(doc);
    await applyProfileIntent(published, look); await applyProfileIntent(published, newer);
    assert.ok(newer.event.editedAt > look.event.editedAt, "new explicit source strictly follows earlier published source at same wall time");
  });

  await t.test("full host writer preserves one lowercase UUID alias but paired profile event fails closed until public native admission supports it", async () => {
    await clean(); const s = makeSession(), original = playbackDoc(s), originalOwner = original.nativeSync.ownerProfileId;
    const owner = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE", doc = JSON.parse(JSON.stringify(original).replaceAll(originalOwner, owner));
    doc.nativeHostPreferences.profiles[owner.toLowerCase()] = doc.nativeHostPreferences.profiles[owner]; delete doc.nativeHostPreferences.profiles[owner];
    const view = projectNativeSync(doc, `account.${s.account.id}`), profile = view.profiles.find((row) => row.id === owner);
    const target = { scope: view.scope, ownerProfileId: owner, profileId: owner, binding: profile.binding };
    const host = createHostIntent(target, { playback: { excludeKeywords: "cam" } }, false, "22222222-2222-4222-8222-222222222222"), candidate = structuredClone(doc);
    applyHostIntent(candidate, host, 0);
    assert.equal(candidate.nativeHostPreferences.profiles[owner], undefined); assert.equal(candidate.nativeHostPreferences.profiles[owner.toLowerCase()].fields.playback.value.preferKeywords, "retained-preference");
    const look = createProfileIntent(target, { playback: { audioLang: "fr" } }), snapshot = structuredClone(candidate);
    await assert.rejects(applyProfileIntent(candidate, look)); assert.deepEqual(candidate, snapshot); assert.equal(look.event, undefined);
  });

  await t.test("native owner add-on event is immutable across lost response and ACKs only its exact bound native receipt", async () => {
    await clean(); const s = makeSession(), doc = playbackDoc(s), server = await startNative(s, doc);
    globalThis.fetch = async (input, init = {}) => String(input).startsWith("https://api.vortx.tv/") ? server.fetch(input, init)
      : json({ id: "synthetic-native-addon", name: "Synthetic Native", version: "1.0.0", resources: [], types: [], catalogs: [] });
    server.losePutResponse(); await store.addAddon("https://native-event.test/manifest.json"); await advance(500);
    const published = await server.read(), event = published.webAddonEdits.events[0];
    assert.equal(event.mutations[0].state, "present"); assert.equal(event.mutations[0].addon.manifest.version, "1.0.0");
    assert.ok(journalsFor(s).some(([, raw]) => Object.keys(JSON.parse(raw).addons).length));
    await advance(3100); assert.equal(server.puts.length, 1); assert.equal((await server.read()).webAddonEdits.events.length, 1);
    const fingerprint = canonicalJSONHashSync(event, "vortx.website-addon.v1\n");
    published.nativeSync.websiteAddonReceipts = { [event.eventId]: { schemaVersion: 1, eventId: event.eventId, counter: event.counter,
      fingerprint: "0".repeat(64), scope: event.scope, ownerProfileId: event.ownerProfileId, profileId: event.profileId, expectedBinding: event.expectedBinding } };
    await server.remote(published); await advance(3100); assert.ok(journalsFor(s).length);
    const accepted = await server.read(); accepted.nativeSync.websiteAddonReceipts[event.eventId].fingerprint = fingerprint;
    await server.remote(accepted); await advance(7000);
    assert.ok(journalsFor(s).length, "receipt of consideration without native materialization cannot ACK install");
    const mutation = event.mutations[0], clock = 1790000001;
    const source = { schemaVersion: 1, counter: event.counter, eventId: event.eventId, fingerprint, observedClock: 1790000000 };
    accepted.nativeSync.addons[event.profileId].records[mutation.transportUrl] = { value: mutation.addon, valueAt: clock, addedAt: clock, removedAt: 0,
      webSources: { addedAt: source, valueAt: source } };
    await server.remote(accepted); await advance(7000);
    assert.equal(journalsFor(s).length, 0); assert.equal(server.puts.length, 1); assert.deepEqual(accepted.nativeSync.profiles, doc.nativeSync.profiles);
  });

  await t.test("recovered revision-linked add-on event cannot publish or ACK another URL or stale manifest", async () => {
    for (const mode of ["different-url", "stale-manifest"]) {
      await clean(); const s = makeSession(), doc = playbackDoc(s), server = await startNative(s, doc);
      globalThis.fetch = async (input, init = {}) => String(input).startsWith("https://api.vortx.tv/") ? server.fetch(input, init)
        : json({ id: "synthetic-linked-addon", name: "Synthetic Linked", version: "1.0.0", resources: [], types: [], catalogs: [] });
      server.fail(); await store.addAddon("https://linked-addon.test/manifest.json"); await advance(500);
      const [journalKey, raw] = journalsFor(s).at(-1), journal = JSON.parse(raw), linked = Object.values(journal.addonEvents)[0];
      assert.ok(linked.intent.event); assert.equal(server.puts.length, 1);
      if (mode === "different-url") {
        linked.intent.mutations[0].url = linked.intent.mutations[0].descriptor.transportUrl = "https://different-linked-addon.test/manifest.json";
        linked.intent.event.mutations[0].transportUrl = linked.intent.event.mutations[0].addon.transportUrl = linked.intent.mutations[0].url;
      } else {
        linked.intent.mutations[0].descriptor.manifest.version = linked.intent.event.mutations[0].addon.manifest.version = "0.5.0";
      }
      const frozen = structuredClone(linked.intent);
      stop(); stop = undefined; await account.signOut(); timers.clear(); local.set(journalKey, JSON.stringify(journal));
      account = await reloadAccountGraph(); await admit(vault, s, account); stop = account.startAccountSync(); await advance(7000);
      assert.equal(server.puts.length, 1, "revision collision never publishes mismatched frozen effect");
      const restored = JSON.parse(journalsFor(s).at(-1)[1]);
      assert.ok(Object.values(restored.addons).some((intent) => intent.url === "https://linked-addon.test/manifest.json" && intent.descriptor.manifest.version === "1.0.0"));
      assert.deepEqual(Object.values(restored.addonEvents)[0].intent, frozen, "invalid linkage remains durable without changing immutable identity");
      assert.equal((await server.read()).webAddonEdits, undefined);
    }
  });

  await t.test("supported native global settings use actual host registers and do not starve held native edits", async () => {
    await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
    settings.updateSettings({ autoplayTrailers: false, directLinksOnly: true, performance: "reduced", sourceOrder: ["torrent"], tmdbKey: "synthetic-host-key" });
    assert.equal(hostJournal(s).filter((edit) => edit.intent.global).length, 3, "supported explicit global edits are durable before upload");
    await advance(900);
    const accepted = await server.read(), fields = accepted.nativeHostPreferences.globals.fields;
    assert.deepEqual([fields["stremiox.autoplayTrailers"].value, fields["stremiox.directLinksOnly"].value, fields["stremiox.performanceMode"].value], [false, true, "reduced"]);
    for (const field of Object.values(fields)) { assert.match(field.actor, /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/); assert.ok(Number.isSafeInteger(field.clock)); }
    assert.deepEqual(accepted.nativeSync, doc.nativeSync); assert.deepEqual(accepted.nativeProviderCredentials, doc.nativeProviderCredentials);
    assert.deepEqual(accepted.futureCarrier, doc.futureCarrier); assert.equal(accepted.profileEdits, undefined);
    assert.equal(accepted.apiKeys, doc.apiKeys, "an unreadable provider register cannot gain a divergent alias");
    assert.ok(journalsFor(s).some(([, raw]) => raw.includes("synthetic-host-key")),
      "metadata edit remains queued while the unrelated globals sync");
    assert.equal(hostJournal(s).filter((edit) => edit.intent.global).length, 0, "only verified host receipts retire their intent");
    assert.equal(hostJournal(s).filter((edit) => !edit.intent.global).length, 1, "playback waits for an authenticated full-register baseline");
    assert.ok(journalsFor(s).some(([, raw]) => JSON.parse(raw).settings.sourceOrder?.[0] === "torrent"), "unsupported core settings stay durable");
    assert.equal(server.maxPuts, 1);
  });

  await t.test("account Watchlist add/remove/re-add is distinct from browser Save and preserves a native null tombstone", async () => {
    await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
    const item = { id: "tt-host-roundtrip", type: "movie", name: "Synthetic host title", poster: "https://fixture.invalid/poster.jpg" };
    store.toggleLibrary(item);
    assert.equal(store.setAccountWatchlist(item, true), true);
    assert.ok(store.inAccountWatchlist(item.id, item.type));
    assert.equal(hostJournal(s).length, 1);
    const pending = hostJournal(s)[0].intent;
    assert.equal(Object.values(pending.fields)[0].addedAt, now / 1000, "native host timestamp uses epoch seconds");
    await advanceToHostAck(s, server, 400, 1);
    const owner = doc.nativeSync.ownerProfileId, field = Object.keys(pending.fields)[0];
    const added = (await server.read()).nativeHostPreferences.profiles[owner].fields[field];
    assert.ok(added.value); assert.equal(hostJournal(s).length, 0);
    assert.equal(store.setAccountWatchlist(item, false), true); assert.ok(!store.inAccountWatchlist(item.id, item.type));
    await advanceToHostAck(s, server, 400, 2);
    const removed = (await server.read()).nativeHostPreferences.profiles[owner].fields[field];
    assert.equal(removed.value, null); assert.ok(removed.clock > added.clock);
    assert.ok(store.inLibrary(item.id), "Watchlist removal never erases a browser Save");
    assert.equal(store.setAccountWatchlist(item, true), true);
    await advanceToHostAck(s, server, 400, 3);
    const readded = (await server.read()).nativeHostPreferences.profiles[owner].fields[field];
    assert.ok(readded.value); assert.ok(readded.clock > removed.clock);
    assert.ok(store.nativeLibraryItems().every((row) => row.id !== item.id), "Watchlist never authors native Library membership");
    const host = { innerHTML: "" }; renderLibrary(host);
    assert.match(host.innerHTML, /data-kind="watchlist"/); assert.match(host.innerHTML, /Saved in this browser/);
  });

  await t.test("lost PUT response keeps one durable Lamport identity and exact readback ACKs without another upload", async () => {
    await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
    server.losePutResponse(); settings.updateSettings({ directLinksOnly: true });
    await advance(900);
    assert.equal(server.puts.length, 1); assert.equal(hostJournal(s).length, 1);
    const planned = structuredClone(hostJournal(s)[0].intent.registers);
    assert.ok(planned); assert.equal(hostJournal(s)[0].intent.accepted, undefined);
    await advance(1000);
    assert.equal(server.puts.length, 1, "exact authenticated receipt avoids an echo PUT");
    assert.equal(hostJournal(s).length, 0);
    assert.deepEqual((await server.read()).nativeHostPreferences.globals.fields["stremiox.directLinksOnly"], planned["stremiox.directLinksOnly"]);
  });

  await t.test("definite CAS rejection replans above a peer clock while a newer same-field local edit survives in-flight PUT", async () => {
    await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
    const release = server.holdPut(); settings.updateSettings({ directLinksOnly: true }); await advance(900);
    assert.equal(server.puts.length, 1);
    const peer = structuredClone(doc);
    peer.nativeHostPreferences.globals.fields["stremiox.directLinksOnly"] = { clock: 900, actor: "ffffffff-ffff-ffff-ffff-ffffffffffff", value: false };
    await server.remote(peer); settings.updateSettings({ directLinksOnly: false });
    release(); await settle(); await advance(800);
    const field = (await server.read()).nativeHostPreferences.globals.fields["stremiox.directLinksOnly"];
    assert.equal(field.value, false); assert.ok(field.clock > 900);
    assert.equal(hostJournal(s).length, 0); assert.equal(settings.getSettings().directLinksOnly, false);
    assert.equal(server.maxPuts, 1); assert.deepEqual((await server.read()).nativeSync, doc.nativeSync);
  });

  await t.test("an ambiguous rejected upload never overwrites a newer peer or ACKs without explicit new user intent", async () => {
    await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
    server.fail(); settings.updateSettings({ directLinksOnly: true }); await advance(900);
    const oldPlan = hostJournal(s)[0].intent.registers;
    const peer = structuredClone(doc);
    peer.nativeHostPreferences.globals.fields["stremiox.directLinksOnly"] = { clock: 1000, actor: "ffffffff-ffff-ffff-ffff-ffffffffffff", value: false };
    await server.remote(peer); FakeSocket.instances.at(-1).update(server.version); await settle(); await advance(1100);
    assert.equal(server.puts.length, 1, "uncertain retry cannot manufacture a higher causal edit");
    assert.deepEqual(hostJournal(s)[0].intent.registers, oldPlan); assert.equal(hostJournal(s).length, 1);
    settings.updateSettings({ directLinksOnly: false }); settings.updateSettings({ directLinksOnly: true }); await advance(900);
    assert.equal((await server.read()).nativeHostPreferences.globals.fields["stremiox.directLinksOnly"].value, true);
    assert.ok((await server.read()).nativeHostPreferences.globals.fields["stremiox.directLinksOnly"].clock > 1000);
    assert.equal(hostJournal(s).length, 0, "a new explicit action may causally supersede the peer");
  });

  await t.test("host intent survives a reload after failed PUT without borrowing another profile binding", async () => {
    await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
    const item = { id: "tmdb:host-reload", type: "series", name: "Reload fixture" };
    server.fail(); assert.equal(store.setAccountWatchlist(item, true), true); await advance(400);
    const captured = structuredClone(hostJournal(s)[0].intent);
    stop(); stop = undefined; await account.signOut(); timers.clear();
    account = await reloadAccountGraph();
    await admit(vault, s, account); stop = account.startAccountSync(); await advance(400);
    assert.equal(hostJournal(s).length, 0);
    const fields = (await server.read()).nativeHostPreferences.profiles[doc.nativeSync.ownerProfileId].fields;
    assert.deepEqual(fields[Object.keys(captured.fields)[0]], captured.registers[Object.keys(captured.fields)[0]], "reload reuses durable actor and clock");
    assert.ok(store.inAccountWatchlist(item.id, item.type));
  });

  await t.test("missing or malformed accepted acknowledgement cannot falsely ACK an unstored host edit against a newer peer", async () => {
    for (const acknowledgement of [{}, { accepted: "true" }]) {
      await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
      globalThis.fetch = async (url, init = {}) => { const response = await server.fetch(url, init); return init.method === "PUT" ? json(acknowledgement) : response; };
      const release = server.holdPut(); settings.updateSettings({ directLinksOnly: true }); await advance(900);
      const peer = structuredClone(doc);
      peer.nativeHostPreferences.globals.fields["stremiox.directLinksOnly"] = { clock: 1500, actor: "ffffffff-ffff-ffff-ffff-ffffffffffff", value: false };
      await server.remote(peer); release(); await settle(); await advance(1100);
      assert.equal(server.puts.length, 1, "unknown worker acknowledgement never enables a causal overwrite");
      assert.equal(hostJournal(s).length, 1, "an edit not actually stored remains durable");
      assert.equal(hostJournal(s)[0].intent.accepted, undefined);
      assert.equal((await server.read()).nativeHostPreferences.globals.fields["stremiox.directLinksOnly"].value, false);
    }
  });

  await t.test("accepted old PUT/readback cannot clear a newer same-field local edit", async () => {
    await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
    const release = server.holdPut(); settings.updateSettings({ directLinksOnly: true }); await advance(900);
    const firstPlan = structuredClone(hostJournal(s)[0].intent.registers);
    settings.updateSettings({ directLinksOnly: false }); release(); await settle();
    assert.equal(hostJournal(s).length, 1);
    assert.equal(Object.values(hostJournal(s)[0].intent.fields)[0], false, "new explicit value survives old exact receipt");
    assert.equal(settings.getSettings().directLinksOnly, false, "old readback does not flash the superseded value");
    await advance(900);
    const result = (await server.read()).nativeHostPreferences.globals.fields["stremiox.directLinksOnly"];
    assert.equal(result.value, false); assert.ok(result.clock > firstPlan["stremiox.directLinksOnly"].clock);
    assert.equal(hostJournal(s).length, 0); assert.equal(server.puts.length, 2); assert.equal(server.maxPuts, 1);
  });

  await t.test("definite accepted host edit may be superseded by a newer peer; receipt shows peer value and never echoes", async () => {
    await clean(); const s = makeSession(), doc = hostDoc(s), server = await startNative(s, doc);
    let peerNeeded = false;
    globalThis.fetch = async (url, init = {}) => {
      if (init.method === "PUT") { const response = await server.fetch(url, init); peerNeeded = true; return response; }
      if (peerNeeded) {
        peerNeeded = false; const peer = await server.read();
        peer.nativeHostPreferences.globals.fields["stremiox.directLinksOnly"] = { clock: 1900, actor: "ffffffff-ffff-ffff-ffff-ffffffffffff", value: false };
        await server.remote(peer);
      }
      return server.fetch(url, init);
    };
    settings.updateSettings({ directLinksOnly: true }); await advance(900);
    assert.equal(hostJournal(s).length, 0, "definite stored edit with a later peer winner is legitimately superseded");
    assert.equal(settings.getSettings().directLinksOnly, false, "after ACK the native peer winner is visible");
    await advance(3100); assert.equal(server.puts.length, 1, "received winner never becomes a fresh local action");
  });

  await t.test("a delayed receive cannot roll back a verified host write, and account switch retires its stale completion", async () => {
    await clean(); const a = makeSession(), docA = hostDoc(a), serverA = await startNative(a, docA);
    const releaseGet = serverA.holdGet(); FakeSocket.instances.at(-1).update(21); await settle();
    settings.updateSettings({ directLinksOnly: true }); await advanceToHostAck(a, serverA, 900, 1);
    assert.equal(hostJournal(a).length, 0); assert.equal(account.accountSyncStatus().receivedVersion, 21);
    releaseGet(); await settle(); assert.equal(settings.getSettings().directLinksOnly, true);
    assert.equal(account.accountSyncStatus().appliedVersion, 21, "older delayed pull never lowers applied revision");
    const releasePut = serverA.holdPut(); settings.updateSettings({ directLinksOnly: false }); await advance(900);
    await until(() => serverA.puts.length === 2, "second account A write is in flight before the switch");
    assert.equal(hostJournal(a).length, 1);
    const b = makeSession(), docB = hostDoc(b), serverB = await serverFor(b, docB);
    await admit(vault, b, account); await until(() => account.accountSyncStatus().appliedVersion === 20, "new account received");
    releasePut(); await settle();
    assert.equal(settings.getSettings().directLinksOnly, false); assert.equal(serverB.puts.length, 0); assert.equal(hostJournal(b).length, 0);
    assert.equal(hostJournal(a).length, 1, "retired completion never ACKs or copies A's journal into B");
    globalThis.fetch = serverA.fetch; await admit(vault, a, account); await advance(400);
    await until(() => hostJournal(a).length === 0, "account A recovered its stored receipt");
    assert.equal(hostJournal(a).length, 0, "A later recovers its own exact stored edit receipt");
    assert.equal(serverA.puts.length, 2, "recovery never creates a third upload");
  });

  await t.test("Watchlist intents remain captured to own-slot binding, while a new action supersedes only the same public profile address", async () => {
    await clean(); const s = makeSession();
    const aSample = nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("03-own-A"));
    const bSample = nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("04-own-B"));
    const a = structuredClone(aSample.document), b = structuredClone(bSample.document);
    for (const doc of [a, b]) doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
    const server = await startNative(s, a), viewer = aSample.playback.profileId;
    profiles.setActiveProfile(viewer);
    const item = { id: "tt-watch-binding", type: "movie", name: "Captured watchlist" };
    server.fail(); assert.equal(store.setAccountWatchlist(item, true), true); await advance(400);
    const capturedA = hostJournal(s)[0].intent.target;
    await server.remote(b); account.applySyncDoc(b);
    assert.equal(store.inAccountWatchlist(item.id, item.type), false, "A's pending action is not projected into B");
    await advance(1000); assert.equal(server.puts.length, 1, "A cannot upload against B's fresh binding");
    assert.equal(store.setAccountWatchlist(item, false), true);
    assert.equal(hostJournal(s).length, 1, "new explicit same host address supersedes the old queued add, not another profile");
    assert.notEqual(hostJournal(s)[0].intent.target.binding, capturedA.binding);
    await advanceToHostAck(s, server, 2100, 2);
    const stored = await server.read(), field = Object.keys(hostJournal(s)[0]?.intent.fields ?? { "watchlist.movie.dHQtd2F0Y2gtYmluZGluZw": null })[0];
    assert.equal(stored.nativeHostPreferences.profiles[viewer].fields[field].value, null);
    assert.equal(hostJournal(s).length, 0);
    a.nativeHostPreferences = stored.nativeHostPreferences; await server.remote(a); account.applySyncDoc(a); await advance(3100);
    assert.equal(store.inAccountWatchlist(item.id, item.type), false, "returning to A never replays its superseded add");
    assert.equal(server.puts.length, 2);
  });

  await t.test("recovered A source is compacted before B reload and cannot resurrect after partial B ACK", async () => {
    await clean(); const s = makeSession();
    const ownerSlot = (sample) => {
      const doc = structuredClone(sample.document), owner = doc.nativeSync.ownerProfileId, viewer = sample.playback.profileId;
      doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
      doc.nativeSync.profiles[owner].profile.account = structuredClone(doc.nativeSync.profiles[viewer].profile.account);
      doc.nativeSync.accountSlots[owner] = structuredClone(doc.nativeSync.accountSlots[viewer]);
      return doc;
    };
    const a = ownerSlot(nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("03-own-A")));
    const b = ownerSlot(nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("04-own-B")));
    const server = await startNative(s, a);
    settings.updateSettings({ directLinksOnly: true, sourceOrder: ["torrent"] });
    const sourceKey = journalsFor(s)[0][0], bindingA = hostJournal(s)[0].intent.target.binding;
    stop(); stop = undefined; await account.signOut(); timers.clear(); session.delete("vortx.web.sync-client.v1");
    await server.remote(b); account = await reloadAccountGraph();
    await admit(vault, s, account); stop = account.startAccountSync(); await until(() => account.accountSyncStatus().appliedVersion === 21, "B loaded while recovered A remains held");
    settings.updateSettings({ directLinksOnly: true }); settings.updateSettings({ directLinksOnly: false });
    const globals = hostJournal(s).filter((edit) => edit.intent.global);
    assert.equal(globals.length, 1); assert.notEqual(globals[0].intent.target.binding, bindingA);
    assert.equal(local.get(sourceKey), undefined, "only after merged checkpoint succeeded is the exact adopted source retired");
    stop(); stop = undefined; await account.signOut(); timers.clear();
    account = await reloadAccountGraph();
    await admit(vault, s, account); stop = account.startAccountSync(); await advance(400);
    assert.equal(hostJournal(s).filter((edit) => edit.intent.global).length, 0, "B ACKs independently while sourceOrder lacks a full playback baseline");
    assert.ok(journalsFor(s).some(([, raw]) => JSON.parse(raw).settings.sourceOrder?.[0] === "torrent"));
    const stored = await server.read(); a.nativeHostPreferences = stored.nativeHostPreferences; await server.remote(a);
    stop(); stop = undefined; await account.signOut(); timers.clear();
    account = await reloadAccountGraph();
    await admit(vault, s, account); stop = account.startAccountSync(); await advance(3100);
    assert.equal(hostJournal(s).filter((edit) => edit.intent.global).length, 0, "old unplanned A cannot be revived from a source or retained global delta");
    assert.equal(server.puts.length, 1); assert.equal(settings.getSettings().directLinksOnly, false);
  });

  await t.test("superseded in-flight A cannot replan after CAS rejection when active slot returns A", async () => {
    await clean(); const s = makeSession();
    const ownerSlot = (sample) => {
      const doc = structuredClone(sample.document), owner = doc.nativeSync.ownerProfileId, viewer = sample.playback.profileId;
      doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
      doc.nativeSync.profiles[owner].profile.account = structuredClone(doc.nativeSync.profiles[viewer].profile.account);
      doc.nativeSync.accountSlots[owner] = structuredClone(doc.nativeSync.accountSlots[viewer]); return doc;
    };
    const a = ownerSlot(nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("03-own-A")));
    const b = ownerSlot(nativeFixture.ownSlotCases.find((sample) => sample.source.startsWith("04-own-B")));
    const server = await startNative(s, a), release = server.holdPut();
    settings.updateSettings({ directLinksOnly: true }); await advance(900);
    await server.remote(b); account.applySyncDoc(b);
    settings.updateSettings({ directLinksOnly: true }); settings.updateSettings({ directLinksOnly: false });
    await server.remote(a); account.applySyncDoc(a); release(); await settle(); await advance(1000);
    assert.equal(server.puts.length, 1, "obsolete A snapshot cannot replan even with a currently matching A binding");
    assert.equal(hostJournal(s).length, 1); assert.equal(Object.values(hostJournal(s)[0].intent.fields)[0], false);
    await server.remote(b); account.applySyncDoc(b); await advance(2100);
    assert.equal(server.puts.length, 2); assert.equal(hostJournal(s).length, 0);
    assert.equal((await server.read()).nativeHostPreferences.globals.fields["stremiox.directLinksOnly"].value, false);
  });

  await t.test("finishing an earlier episode syncs only that episode and cannot follow a viewer switch", async () => {
    await clean();
    const s = makeSession();
    const item = { id: "tt555555", type: "series", name: "Synthetic" };
    const later = { ...item, resumeId: item.id + ":1:5" };
    const earlier = { ...item, resumeId: item.id + ":1:2" };
    const stale = { ...item, v: earlier.resumeId, t: 15, d: 100, lastWatched: now - 1000 };
    const initial = { ...legacyDoc(), webProgress: { owner: [stale], byProfile: { other: [stale] } } };
    const server = await serverFor(s, initial);
    await admit(vault, s, account);
    account.applySyncDoc(initial);
    const owner = profiles.activeProfileId();
    store.recordProgress(later, 50, 100);
    const video = Object.assign(new EventTarget(), { currentTime: 22, duration: 100 });
    player.__playerTestHooks.wireProgress(video, earlier, store.captureProgressAdmission());
    video.dispatchEvent(new Event("timeupdate"));
    video.currentTime = video.duration;
    video.ended = true;
    video.dispatchEvent(new Event("ended"));
    const overlay = profiles.addProfile("Overlay", "🦊");
    store.recordProgress(earlier, 42, 100);
    video.dispatchEvent(new Event("ended"));
    assert.equal(store.cwPosition(earlier.resumeId), 42, "retired listener cannot finish the new viewer's episode");
    await advance(1000);
    const doc = await server.read();
    assert.deepEqual(doc.webProgress.owner.map(e => e.v), [later.resumeId], "covered stale and queued rows stay out of the live array");
    assert.deepEqual(doc.webProgress.byProfile.other, [stale]);
    assert.equal(doc.webProgress.byProfile[overlay.id][0].t, 42);
    assert.equal(doc.webProgress.removed?.owner?.length ?? 0, 0, "native title dismissals do not carry episode finishes");
    profiles.setActiveProfile(owner);
    local.delete("vortx.web.cw.v1");
    local.delete("vortx.web.cw.removed.v1");
    account.applySyncDoc({ ...doc, vortx: { ...doc.vortx, library: [stale] } });
    assert.equal(store.cwPosition(earlier.resumeId), 0, "a fresh browser suppresses old app rows too");
    assert.equal(store.cwResumeId(item.id), later.resumeId);
    account.applySyncDoc({ ...doc, webProgress: { ...doc.webProgress, owner: [{ ...stale, lastWatched: now + 1 }] } });
    assert.equal(store.cwResumeId(item.id), earlier.resumeId, "a later remote rewatch is live");
  });

  await t.test("a browser finish reveals the next eligible native episode without reopening reset or dismissed history", async () => {
    await clean();
    const s = makeSession(), doc = hostDoc(s), owner = doc.nativeSync.ownerProfileId;
    const watch = doc.nativeSync.watches[owner], template = watch.log["tt-saved:1:2"];
    const item = { id: "tt787878", type: "series", name: "Synthetic" };
    const earlier = item.id + ":1:2", later = item.id + ":1:5";
    const stamp = Math.floor(now / 1000) - 120;
    watch.log = {};
    watch.contexts = {};
    for (const [key, position, time] of [[later, 41000, stamp], [earlier, 31000, stamp + 30]]) {
      watch.log[key] = { ...template, resume_ms: position, resume_at: time };
      watch.contexts[key] = { name: item.name, type: item.type, metaId: item.id, videoId: key, durationMs: 100000, updatedAt: time };
    }
    const original = structuredClone(doc);
    const server = await startNative(s, doc);
    assert.deepEqual(projectNativeSync(doc).continueByProfile[owner].map(row => row.resumeId), [earlier]);
    assert.equal(store.cwPosition(later), 0, "only a browser finish may uncover an alternate native row");
    store.recordProgress({ ...item, resumeId: earlier }, 95, 100);
    const check = () => {
      assert.equal(store.cwPosition(earlier), 0);
      assert.equal(store.cwResumeId(item.id), later, "E5 has no browser row and must come from the native watch log");
      assert.equal(store.cwPosition(later), 41);
    };
    check();
    assert.deepEqual(doc, original);
    // Another progress write must not turn projected native rows into permanent local plays.
    store.recordProgress({ id: "tt909090", type: "movie", name: "Other" }, 20, 100);
    const absent = structuredClone(doc);
    delete absent.nativeSync.watches[owner].log[later];
    account.applySyncDoc(absent);
    assert.equal(store.cwPosition(later), 0, "a withdrawn native-only row cannot survive in a local snapshot");
    account.applySyncDoc(doc);
    check();
    for (const [key, field] of [[later, "watched_at"], [later, "reset_at"], [later, "removed_at"],
      [item.id, "removed_at"], [item.id, "reset_at"], [item.id, "watched_at"]]) {
      const changed = structuredClone(doc);
      const log = changed.nativeSync.watches[owner].log;
      log[key] = { ...(log[key] ?? {}), [field]: stamp + 15 };
      assert.ok(account.applySyncDoc(changed));
      assert.equal(store.cwPosition(later), 0, `${field} on ${key} still applies before the fallback`);
    }
    const rewatch = structuredClone(doc);
    rewatch.nativeSync.watches[owner].log[earlier].resume_at = Math.floor(now / 1000) + 2;
    account.applySyncDoc(rewatch);
    assert.equal(store.cwResumeId(item.id), earlier);
    assert.equal(store.cwPosition(later), 0);
    account.applySyncDoc(doc);
    check();
    store.clearProgress(item.id);
    assert.equal(store.cwResumeId(item.id), null);
    const linked = structuredClone(doc), linkedWatch = linked.nativeSync.watches[owner];
    linkedWatch.identityLinks = [[item.id, "tmdb:787878"]];
    linkedWatch.contexts[later].metaId = "tmdb:787878";
    linkedWatch.contexts[later].videoId = "tmdb:787878:1:5";
    assert.ok(account.applySyncDoc(linked));
    assert.equal(store.cwPosition("tmdb:787878:1:5"), 0, "a dismissed title cannot reappear under a linked sibling ID");
    await advance(1000);
    assert.equal(server.puts.length, 0);
    assert.deepEqual(await server.read(), original);
  });

  for (const action of ["finish", "dismiss"]) await t.test(`linked opaque episode honors a prior TMDB ${action} after IMDb wins`, async () => {
    await clean();
    const s = makeSession(), doc = hostDoc(s), owner = doc.nativeSync.ownerProfileId;
    const watch = doc.nativeSync.watches[owner], stamp = Math.floor(now / 1000) - 120;
    const tmdb = "tmdb:545454", imdb = "tt545454", earlier = imdb + ":1:2", later = "video-five";
    const prior = action === "finish" ? later : tmdb + ":1:3";
    const context = { type: "series", name: "Synthetic", metaId: tmdb, durationMs: 100000, updatedAt: stamp };
    watch.log = { [prior]: { resume_ms: 41000, resume_at: stamp } };
    watch.contexts = { [prior]: { ...context, videoId: prior } };
    const server = await startNative(s, doc);
    assert.equal(store.cwResumeId(tmdb), prior);
    if (action === "finish") store.recordProgress({ ...context, id: tmdb, resumeId: prior }, 95, 100);
    else store.clearProgress(tmdb);
    assert.equal(store.cwResumeId(tmdb), null);

    watch.identityLinks = [[tmdb, imdb]];
    watch.log = { [later]: { resume_ms: 41000, resume_at: stamp }, [earlier]: { resume_ms: 31000, resume_at: stamp + 30 } };
    watch.contexts = { [later]: { ...context, videoId: later }, [earlier]: { ...context, metaId: imdb, videoId: earlier } };
    assert.ok(account.applySyncDoc(doc));
    assert.equal(store.cwResumeId(imdb), earlier);
    store.recordProgress({ ...context, id: imdb, resumeId: earlier }, 95, 100);
    assert.equal(store.cwPosition(later), 0, "the promoted display ID must not erase the alternate's original marker");
    if (action === "finish") {
      await advance(5000);
      watch.log[later].resume_at = Math.floor(now / 1000) - 2;
      watch.log[earlier].resume_at = Math.floor(now / 1000) - 1;
      account.applySyncDoc(doc);
      store.recordProgress({ ...context, id: imdb, resumeId: earlier }, 95, 100);
      assert.equal(store.cwResumeId(imdb), later, "a genuine later rewatch is still eligible");
      assert.equal(store.cwPosition(later), 41);
    }
    assert.equal(server.puts.length, 0);
  });

  for (const inProgress of [false, true]) await t.test(`a promoted opaque finish follows only its native source when IMDb disappears (browser progress ${inProgress})`, async () => {
    await clean();
    const s = makeSession(), doc = hostDoc(s), owner = doc.nativeSync.ownerProfileId;
    const watch = doc.nativeSync.watches[owner], stamp = Math.floor(now / 1000) - 120;
    const tmdb = "tmdb:565656", imdb = "tt565656", earlier = imdb + ":1:2", later = "video-five";
    const context = { type: "series", name: "Synthetic", metaId: tmdb, durationMs: 100000, updatedAt: stamp };
    watch.identityLinks = [[tmdb, imdb, "tmdb:999999"]];
    watch.log = { [later]: { resume_ms: 41000, resume_at: stamp }, [earlier]: { resume_ms: 31000, resume_at: stamp + 30 } };
    watch.contexts = { [later]: { ...context, videoId: later }, [earlier]: { ...context, metaId: imdb, videoId: earlier } };
    const server = await startNative(s, doc);
    store.recordProgress({ ...context, id: imdb, resumeId: earlier }, 95, 100);
    assert.equal(store.cwResumeId(imdb), later);
    store.recordProgress({ ...context, id: "tt414141", resumeId: later }, 95, 100);
    assert.equal(store.cwResumeId(imdb), later, "another title using the same video ID cannot borrow this promotion");
    if (inProgress) store.recordProgress({ ...context, id: imdb, resumeId: later }, 67, 100);
    store.recordProgress({ ...context, id: imdb, resumeId: later }, 95, 100);
    assert.equal(store.cwPosition(later), 0);
    delete watch.log[earlier];
    assert.ok(account.applySyncDoc(doc));
    assert.equal(store.cwPosition(later), 0, "the original TMDB record must remain finished after promotion ends");
    for (const id of ["tmdb:999999", "tt717171"]) {
      const other = structuredClone(doc);
      other.nativeSync.watches[owner].contexts[later].metaId = id;
      account.applySyncDoc(other);
      assert.equal(store.cwPosition(later), 41, "a shared opaque label or an unused alias is not the played episode");
    }
    watch.log[later].resume_at = Math.floor(now / 1000) + 2;
    account.applySyncDoc(doc);
    assert.equal(store.cwPosition(later), 41, "a fresh rewatch still supersedes the paired finish");
    assert.equal(server.puts.length, 0);
  });

  const progressSlots = (s) => ["03-own-A", "04-own-B"].map((prefix) => {
    const sample = nativeFixture.ownSlotCases.find(row => row.source.startsWith(prefix));
    const doc = structuredClone(sample.document), owner = doc.nativeSync.ownerProfileId, viewer = sample.playback.profileId;
    doc.nativeSync.scope = doc.nativeHostPreferences.scope = `account.${s.account.id}`;
    doc.nativeSync.profiles[owner].profile.account = structuredClone(doc.nativeSync.profiles[viewer].profile.account);
    doc.nativeSync.accountSlots[owner] = structuredClone(doc.nativeSync.accountSlots[viewer]);
    return doc;
  });

  await t.test("offline A to B to A folds only A's old progress under its new finish, also after reload", async () => {
    await clean();
    const s = makeSession(), [a, b] = progressSlots(s);
    const server = await serverFor(s, a);
    await admit(vault, s, account);
    assert.ok(account.applySyncDoc(a));
    profiles.setActiveProfile(a.nativeSync.ownerProfileId);
    const earlier = { id: "tt828281", type: "series", name: "Sample", resumeId: "tt828281:1:2" };
    const later = { ...earlier, resumeId: "tt828281:1:5" };
    store.recordProgress(later, 62, 100);
    store.recordProgress(earlier, 20, 100);
    account.applySyncDoc(b);
    store.recordProgress(earlier, 47, 100);
    account.applySyncDoc(a);
    store.recordProgress(earlier, 95, 100);
    const check = () => {
      assert.equal(store.cwPosition(earlier.resumeId), 0, "A's archived row must not displace A's finish");
      assert.equal(store.cwPosition(later.resumeId), 62);
      account.applySyncDoc(b);
      assert.equal(store.cwPosition(earlier.resumeId), 47);
      assert.equal(store.cwPosition(later.resumeId), 0);
      account.applySyncDoc(a);
    };
    check();
    await account.signOut();
    await reloadAccountGraph(s);
    assert.equal(account.currentSession().account.id, s.account.id);
    assert.ok(account.applySyncDoc(a));
    profiles.setActiveProfile(a.nativeSync.ownerProfileId);
    check();
    await advance(1000);
    assert.equal(server.puts.length, 0);
    assert.equal(Object.keys(JSON.parse(journalsFor(s)[0][1]).progress).length, 2);
  });

  for (const legacy of [false, true]) await t.test(`retired progress journals keep slot A separate from ${legacy ? "legacy" : "slot B"} at the same scope`, async () => {
    await clean();
    const s = makeSession(), [a, b] = progressSlots(s);
    const server = await serverFor(s, legacy ? legacyDoc() : b);
    const binding = doc => projectNativeSync(doc).profiles.find(profile => profile.main).binding;
    const item = { id: "tt828282", type: "series", name: "Sample", v: "tt828282:1:2", t: 43, d: 100, lastWatched: now };
    const { episodeFinishKeys } = await import("./continue-watching-dedupe.ts");
    const finish = { keys: [...episodeFinishKeys(item, item.v)], removedAt: now };
    const pending = [
      { entries: [{ ...item, v: "tt828282:1:5" }], tombstones: [finish], scope: "", binding: binding(a) },
      { entries: [item], tombstones: [], ...(legacy ? {} : { scope: "", binding: binding(b) }) },
    ];
    for (const [index, intent] of pending.entries()) {
      local.set(`vortx.web.sync-intents.v1.${s.account.id}.offline-${index}`, JSON.stringify({
        accountId: s.account.id, editedAt: now + index, progress: { "": { ...intent, revision: 1 } },
      }));
    }
    await admit(vault, s, account);
    if (legacy) {
      account.applySyncDoc(legacyDoc());
      await advance(1000);
      const result = (await server.read()).webProgress;
      assert.deepEqual(result.owner, [item], "only unbound edits can reach the legacy document");
      assert.equal(result.finished, undefined);
      assert.equal(Object.values(JSON.parse(journalsFor(s)[0][1]).progress)[0].binding, binding(a));
    } else {
      account.applySyncDoc(b);
      profiles.setActiveProfile(b.nativeSync.ownerProfileId);
      assert.equal(store.cwPosition(item.v), 43, "a different account slot's simultaneous finish cannot suppress this row");
      assert.equal(store.cwPosition("tt828282:1:5"), 0);
      account.applySyncDoc(a);
      assert.equal(store.cwPosition(item.v), 0);
      assert.equal(store.cwPosition("tt828282:1:5"), 43);
      assert.equal(server.puts.length, 0);
    }
  });

  await t.test("an unsent episode finish survives a failed write and journal replay in a fresh browser", async () => {
    await clean();
    const s = makeSession(), server = await serverFor(s, legacyDoc());
    await admit(vault, s, account);
    account.applySyncDoc(legacyDoc());
    const item = { id: "tt88888", type: "series", name: "Synthetic" };
    const later = { ...item, resumeId: item.id + ":1:5" };
    const earlier = { ...item, resumeId: item.id + ":1:2" };
    store.recordProgress(later, 50, 100);
    store.recordProgress(earlier, 60, 100);
    store.recordProgress(earlier, 95, 100);
    server.fail();
    await advance(1000);
    const intent = Object.values(JSON.parse(journalsFor(s)[0][1]).progress).find(edit => edit.scope === "" && !edit.binding);
    assert.deepEqual(intent.entries.map(row => row.v), [later.resumeId]);
    assert.equal(intent.tombstones.length, 1);
    await account.signOut();
    session.delete("vortx.web.sync-client.v1");
    await reloadAccountGraph(s);
    assert.equal(account.currentSession().account.id, s.account.id);
    await advance(1000);
    await until(() => !journalsFor(s).length, "the released progress journal is acknowledged");
    const doc = await server.read();
    assert.deepEqual(doc.webProgress.owner.map(row => row.v), [later.resumeId]);
    assert.deepEqual(doc.webProgress.finished.owner, intent.tombstones);
    assert.equal(doc.webProgress.removed, undefined);
  });

  await t.test("first successful retry after offline admits just-received history",async () => {
   await clean();
   const s=makeSession();
   const doc=legacyDoc();
   const [main]=doc.vortx.profiles;
   main.locked=false; main.pinHash=""; main.settings.isKids=false;
   doc.vortx.continueWatching=[{id:"tt333",type:"movie",v:"tt333",name:"Synthetic",t:200,d:1000,lastWatched:1700000000000}];
   const server=await serverFor(s,doc);
   await admit(vault,s,account);
   server.failGet();
   stop=account.startAccountSync();
   await until(()=>account.accountSyncStatus().unavailable===true,"failed first read");
   await account.retryAccountSync();
   assert.equal(account.accountSyncStatus().appliedVersion,20);
   assert.equal(account.accountSyncStatus().unavailable,undefined);
   const stats=()=>store.openWatchHistory(profiles.activeProfileId())?.openStats()?.read()?.entries?.length;
   const retried=stats();
   assert.equal(store.continueWatching().find(entry => entry.id === "tt333")?.position,200);
   await account.retryAccountSync();
   assert.equal(stats(),1,"subsequent retry permitted");
   assert.equal(retried,1,"first successful retry should suffice");
  });

  await t.test("reentrant replacement must not adopt the prior main's recovery proofs",async () => {
   await clean();
   const s=makeSession();
   const legacy=(id,rows)=>({vortx:{profiles:[{id,main:true,name:id,locked:false,pinHash:"",settings:{isKids:false}}],continueWatching:rows}});
   const row={id:"tt001",type:"movie",v:"tt001",name:"Synthetic",t:200,d:1000,lastWatched:1700000000000};
   const server=await serverFor(s,legacy("main-a",[row]));
   await admit(vault,s,account);
   server.failGet();
   stop=account.startAccountSync();
   await until(()=>account.accountSyncStatus().unavailable===true,"failed first read");
   let rebound=false;
   const rebind=()=>{
     if(profiles.activeProfile().name!=="main-a")return;
     window.removeEventListener("vortx:profile-changed",rebind);
     rebound=account.applySyncDoc(legacy("main-b",[]));
   };
   window.addEventListener("vortx:profile-changed",rebind);
   await account.retryAccountSync();
   assert.equal(account.accountSyncStatus().appliedVersion,20);
   assert.ok(rebound);
   assert.equal(profiles.activeProfile().name,"main-b");
   const records=store.openWatchHistory(profiles.activeProfileId())?.openStats()?.read().entries;
   assert.equal(records?.length,0,"a new grant cannot certify the prior grant's accepted row");
  });

  // Earlier versions retired recommendation slots even for a purely web account.
  // A title and its progress belong to the selected viewer, not that optional store.
  for (const layout of ["single", "owner", "second"]) for (const document of [
    {}, { addons: [], vortx: { deletedAddons: [], deletedAddonsTs: {} } }
  ]) {
    await t.test("browser-only upgrade retains local playback and progress " + layout + " " + Object.keys(document).length, async () => {
      await clean();
      local.clear(); session.clear();
      const s = makeSession();
      await reloadAccountGraph(s);
      const main = profiles.profiles()[0];
      if (layout !== "single") profiles.addProfile("Second", "A");
      if (layout !== "second") profiles.setActiveProfile(main.id);
      const id = profiles.activeProfileId();
      const key = "vortx.web.profiles.v1";
      local.set(key, JSON.stringify(profiles.profiles().map(p => ({ ...p, recommendationSlot: "retired" }))));
      await reloadAccountGraph(s);
      const server = await serverFor(s, document);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      await account.hydrateFromAccount(s);
      const viewing = store.captureProgressAdmission(), playing = store.captureProgressAdmission(undefined, true);
      assert.equal(profiles.activeProfileId(), id);
      assert.equal(viewing(), true, "open the title");
      assert.equal(playing(), true, "play the title");
      assert.equal(profiles.localRecommendationSlot(id), null);
      assert.equal(profiles.movieCountSlot(id), null);
      assert.equal(server.puts.length, 0);
      const item = { id:"tt9100021", type:"series", name:"Local", resumeId:"tt9100021:1:2" };
      store.recordProgress(item, 30, 100, playing);
      assert.equal(store.cwPosition(item.resumeId), 30);
      await advance(1_000);
      const saved = (await server.read()).webProgress;
      assert.equal((layout === "second" ? saved.byProfile[id] : saved.owner)[0].t, 30);
      assert.equal(playing(), true, "own write does not stop playback");
      assert.equal(saved.owner?.length ?? 0, layout === "second" ? 0 : 1);
      account.applySyncDoc({ vortx: { profiles: [], deletedProfiles: [id] } });
      assert.equal(playing(), false);
      account.applySyncDoc(document);
      assert.equal(store.captureProgressAdmission()(), false, "a sparse reply cannot undo removal");
    });
  }

  for (const initial of ["empty", "addons"]) {
    await t.test("browser-only Up Next retains an explicit off without granting other slots: " + initial, async () => {
      await clean();
      const s = makeSession();
      local.clear(); session.clear();
      await reloadAccountGraph(s);
      const { upNextSettings } = await import("./upNext.ts?auth-fixture=realtime-reload-" + reloadGeneration);
      const id = profiles.activeProfileId();
      const read = () => upNextSettings(id);
      assert.equal(read(), null, "no first receipt yet");
      let published = 0;
      window.addEventListener("vortx:profile-changed", event => {
        if (event.detail?.fromSync && read()?.values.autoplay === true) published++;
      });
      const doc = { addons: [], vortx: { deletedAddons: [], deletedAddonsTs: {} } };
      const server = await serverFor(s, doc);
      if (initial === "empty") globalThis.fetch = async () => json({}, 404);
      stop = account.startAccountSync();
      await until(() => account.accountSyncStatus().empty || account.accountSyncStatus().appliedVersion === 20, "first read");
      globalThis.fetch = server.fetch;
      assert.equal(read()?.values.autoplay, true);
      assert.ok(published, "an open Settings view can refresh on the first confirmed read");
      assert.equal(profiles.movieCountSlot(id), null);
      assert.equal(profiles.localRecommendationSlot(id), null);
      assert.equal(read().toggle("autoplay"), true);
      const playing = read(), progress = store.captureProgressAdmission(), metadata = captureMetadataScope();
      await server.remote({ ...doc, addons: ["https://example.test/b/manifest.json"] });
      await account.retryAccountSync();
      assert.equal(progress(), true);
      assert.equal(metadata(), true);
      assert.equal(playing.read()?.autoplay, false);
      assert.equal(read()?.values.autoplay, false);
      assert.equal(profiles.movieCountSlot(id), null);
      stop(); stop = undefined;
      await reloadAccountGraph(s);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      await account.hydrateFromAccount(s);
      const reloaded = await import("./upNext.ts?auth-fixture=realtime-reload-" + reloadGeneration);
      const old = reloaded.upNextSettings(id);
      assert.equal(old?.values.autoplay, false);
      const another = profiles.addProfile("Other", "A");
      profiles.setActiveProfile(id);
      profiles.deleteProfile(another.id);
      assert.equal(old.read(), null);
      assert.equal(old.toggle("autoplay"), false);
      assert.equal(reloaded.upNextSettings(id)?.values.autoplay, false);
    });
  }

  for (const [name, claim] of [
    ["deletion", { vortx: { profiles: [], deletedProfiles: ["previous"] } }],
    ["locked", { vortx: { profiles: [{ id: "remote", main: true, locked: true, pinHash: "fixture-only" }] } }],
    ["kids", { vortx: { profiles: [{ id: "remote", main: true, settings: { isKids: true } }] } }],
    ["replacement", legacyDoc()],
    ["edit", { profileEdits: { roster: [] } }],
  ]) {
    await t.test("browser-only Up Next cannot revive a claimed owner after " + name, async () => {
      await clean();
      const s = makeSession();
      local.clear(); session.clear();
      await reloadAccountGraph(s);
      const server = await serverFor(s, { addons: [] });
      assert.equal(account.currentSession()?.account.id, s.account.id);
      await account.hydrateFromAccount(s);
      const id = profiles.activeProfileId();
      const { upNextSettings } = await import("./upNext.ts?auth-fixture=realtime-reload-" + reloadGeneration);
      const previous = upNextSettings(id);
      assert.equal(previous?.values.autoplay, true);
      account.applySyncDoc(claim);
      assert.equal(previous.read(), null);
      assert.equal(previous.toggle("autoplay"), false);
      account.applySyncDoc({ addons: [] });
      assert.equal(upNextSettings(id), null);
      await reloadAccountGraph(s);
      globalThis.fetch = server.fetch;
      assert.equal(account.currentSession()?.account.id, s.account.id);
      await account.hydrateFromAccount(s);
      const reloaded = await import("./upNext.ts?auth-fixture=realtime-reload-" + reloadGeneration);
      assert.equal(reloaded.upNextSettings(id), null);
    });
  }

  for (const limit of ["locked", "maturity", "pin", "kids"]) {
    await t.test("a fresh player cannot reopen after a confirmed restriction: " + limit, async () => {
      await clean();
      const s = makeSession(), doc = legacyDoc();
      const main = doc.vortx.profiles[0];
      Object.assign(main, { locked:false, pinHash:"" });
      main.settings.isKids = false;
      const server = await serverFor(s, doc);
      await admit(vault, s, account);
      await account.hydrateFromAccount(s);
      const playing = store.captureProgressAdmission();
      assert.equal(playing(), true);
      if (limit === "maturity") main.maturityCeiling = 12;
      else if (limit === "kids") main.settings.isKids = true;
      else if (limit === "pin") main.pinHash = "fixture-only-new";
      else main.locked = true;
      const item = { id:"tt9100021", type:"series", name:"Local", resumeId:"tt9100021:1:2" };
      for (let pass = 0; pass < 2; pass++) {
        assert.equal(account.applySyncDoc(doc), true);
        const fresh = store.captureProgressAdmission();
        const journals = journalsFor(s), before = store.webProgressTombstones();
        store.recordProgress(item, 30, 100, fresh);
        assert.deepEqual([fresh(), store.cwPosition(item.resumeId)], [false, 0]);
        store.recordProgress(item, 100, 100, fresh);
        assert.deepEqual(store.webProgressTombstones(), before);
        assert.deepEqual(journalsFor(s), journals);
        assert.equal(server.puts.length, 0);
        assert.ok(profiles.selectedStorageProfile(), "read-only viewer selection stays available");
      }
      delete main.maturityCeiling;
      Object.assign(main, { locked:false, pinHash:"" });
      main.settings.isKids = false;
      assert.equal(account.applySyncDoc(doc), true);
      assert.equal(store.captureProgressAdmission()(), true, "a fresh positive confirmation can play");
      assert.equal(playing(), false, "the first request cannot revive across permission loss and restoration");
    });
  }

  await t.test("a new page cannot approve a cached legacy profile with an unfamiliar limit", async () => {
    await clean();
    const key = "vortx.web.profiles.v1", s = makeSession();
    local.clear(); session.clear();
    await reloadAccountGraph(s);
    assert.equal(account.currentSession()?.account.id, s.account.id);
    const owner = profiles.profiles()[0];
    local.set(key, JSON.stringify([{ ...owner, futureLimit:true }]));
    await reloadAccountGraph(s);
    assert.equal(account.currentSession()?.account.id, s.account.id);
    assert.equal(profiles.profiles()[0].id, owner.id);
    assert.ok(profiles.selectedStorageProfile());
    assert.equal(store.captureProgressAdmission()(), false);
  });

  for (const doc of [legacyDoc(), structuredClone(nativeFixture.cases[0].document), { addons: [] }]) {
    await t.test("a second tab without this tab's session key leaves the active profile intact " + Object.keys(doc)[0], async () => {
      await clean();
      local.clear(); session.clear();
      const s = makeSession(), key = "vortx.web.profiles.v1";
      await reloadAccountGraph(s);
      await serverFor(s, doc);
      assert.equal(account.currentSession()?.account.id, s.account.id);
      await account.hydrateFromAccount(s);
      const saved = local.get(key), pair = [...session];
      assert.ok(JSON.parse(saved)[0].badgeAccount);
      session.clear();
      await reloadAccountGraph();
      assert.equal(account.currentSession(), null);
      assert.equal(vault.sessionOwner().mode, "blocked");
      assert.equal(local.get(key), saved, "opening another tab cannot clear the active owner's badge binding");
      assert.equal(store.captureProgressAdmission()(), false, "the second tab has no rights to the first tab's history");
      for (const [k, v] of pair) session.set(k, v);
      await reloadAccountGraph();
      assert.equal(account.currentSession()?.account.id, s.account.id);
    });
  }

  await t.test("ordinary playback observes a legacy viewer retirement in another tab before sync", async () => {
    await clean();
    const s = makeSession(), key = "vortx.web.profiles.v1";
    local.clear(); session.clear();
    await reloadAccountGraph(s);
    const doc = legacyDoc();
    Object.assign(doc.vortx.profiles[0], { locked:false, pinHash:"" });
    doc.vortx.profiles[0].settings.isKids = false;
    await serverFor(s, doc);
    assert.equal(account.currentSession()?.account.id, s.account.id);
    await account.hydrateFromAccount(s);
    const owner = profiles.profiles()[0], admitted = store.captureProgressAdmission();
    const [live] = JSON.parse(local.get(key));
    assert.equal(owner.id, live.id);
    assert.notEqual(live.recommendationSlot, "retired");
    assert.equal(admitted(), true);
    local.set(key, JSON.stringify([{ ...live, name:"Renamed" }]));
    assert.equal(admitted(), true);
    for (const flags of [{ recommendationSlot:"retired" }, { recommendationSlot:"a".repeat(64) }, { locked:true }, { maturityCeiling:12 }]) {
      local.set(key, JSON.stringify([{ ...live, ...flags }]));
      window.dispatchEvent(Object.assign(new Event("storage"), { key }));
      assert.equal(admitted(), false, "a cached local ID cannot carry a replacement viewer");
    }
  });

  await t.test("browser-only Up Next rejects an unverified local owner or a replacement in another tab", async () => {
    await clean();
    const s = makeSession(), key = "vortx.web.profiles.v1";
    local.clear(); session.clear();
    await reloadAccountGraph(s);
    await serverFor(s, { addons: [] });
    assert.equal(account.currentSession()?.account.id, s.account.id);
    await account.hydrateFromAccount(s);
    const id = profiles.activeProfileId(), [owner] = JSON.parse(local.get(key));
    const { upNextSettings } = await import("./upNext.ts?auth-fixture=realtime-reload-" + reloadGeneration);
    for (const flags of [{ kids: true }, { restricted: true }, { locked: true }, { pending: true }, { id: "replacement" }]) {
      const previous = upNextSettings(id);
      assert.equal(previous?.values.autoplay, true);
      local.set(key, JSON.stringify([{ ...owner, ...flags }]));
      assert.equal(previous.read(), null);
      assert.equal(previous.toggle("autoplay"), false);
      assert.equal(upNextSettings(id), null);
      local.set(key, JSON.stringify([owner]));
    }
    const previous = upNextSettings(id);
    await account.signOut();
    assert.equal(previous.toggle("autoplay"), false);
  });
});
