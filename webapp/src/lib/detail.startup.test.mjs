import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { setMaxListeners } from "node:events";
import { deferred, Locks, seedOwned, session, Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";
import { movie, namedRow, series, tick } from "./continuePlayback.fixtures.mjs";

// Keep the saved viewer across reloads but give each document its own
// session, account and Detail listeners. The player sink records Play.
let realm = 0;
async function reload(viewer) {
  globalThis.window = Object.assign(new EventTarget(), { matchMedia: () => ({ matches: false }), setTimeout, clearTimeout });
  setMaxListeners(40, window);
  globalThis.HTMLElement = class extends EventTarget {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  document.body.innerHTML = '<div id="detail-host"></div>';
  globalThis.location = { hash: "#/detail/series/" + series.id, origin: "https://shell.invalid" };
  seedOwned(viewer);
  const query = "?auth-fixture=episode-startup-" + ++realm;
  const vault = await import("./vault.ts" + query);
  const account = await import("./account.ts" + query);
  const store = await import("./store.ts" + query);
  const profiles = await import("./profiles.ts" + query);
  vault.startSessionAuthority();
  account.currentSession();
  return { query, account, store, profiles };
}

for (const race of ["pending PIN", "both replies", "Back", "changed owner", "before frame", "changed native", "native film", "changed film"]) {
  test("startup keeps only this explicit selection · " + race, { timeout: 10000 }, async t => {
    const film = race.endsWith("film");
    const title = film ? movie : series;
    const native = film || race === "before frame" || race === "changed native";
    const viewer = session(), url = "https://fixture.invalid/manifest.json";
    const manifest = { id: "installed", name: "Installed", version: "1.0.0", types: [title.type], resources: ["meta","stream"], catalogs: [] };
    const doc = native ? JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document :
      { vortx: { profiles: [{ id: "home", name: "Viewer", main: true, locked: true,
        pinHash: "fixture-only", settings: { isKids: false, playback: { audioLang: "en" } } }], addons: [{ transportUrl: url }], updatedAt: 10 } };
    const scope = "account." + viewer.account.id;
    if (native) {
      doc.nativeSync.scope = doc.nativeHostPreferences.scope = scope;
      const roster = doc.nativeSync.addons[doc.nativeSync.ownerProfileId];
      const row = Object.values(roster.records)[0];
      roster.records = { [url]: { ...row, value: { ...row.value, transportUrl: url, manifest } } };
    }
    globalThis.localStorage = new Storage();
    globalThis.sessionStorage = new Storage();
    localStorage.setItem("vortx.web.addons.v1", JSON.stringify([url]));
    Object.defineProperty(globalThis, "navigator", { configurable: true, value: { onLine: true, locks: new Locks() } });
    const checking = deferred(), validate = deferred(), started = deferred(), old = deferred();
    let reads = 0, next = 0;
    const blocked = native ? 0 : race === "both replies" ? 2 : 1;
    const row = (n, slot) => film ? namedRow(false, slot) : namedRow(true, slot, "Seaside.S01E0" + n);
    globalThis.fetch = async input => {
      const { hostname, pathname } = new URL(String(input));
      if (pathname === "/v1/auth/me") {
        checking.resolve();
        await validate.promise;
        return Response.json({ account: viewer.account });
      }
      if (pathname === "/manifest.json") return Response.json(hostname === "fixture.invalid" ? manifest :
        { ...manifest, id: "metadata", resources: ["meta"] });
      if (pathname.includes("/meta/")) return Response.json({ meta: title });
      if (pathname.includes("/stream/") && hostname === "fixture.invalid") {
        const n = film ? 1 : Number(decodeURIComponent(pathname).match(/:(\d+)\.json$/)?.[1]);
        const slot = n === 1 ? ++reads : ++next;
        started.resolve();
        if (n === 1 && slot <= blocked) await old.promise;
        return Response.json({ streams: [row(n, slot)] });
      }
      return Response.json({}, { status: 404 });
    };
    const warm = await reload(viewer);
    assert.ok(warm.account.applySyncDoc(structuredClone(doc)));
    if (native) {
      const second = Object.keys(doc.nativeSync.profiles).find(id => id !== doc.nativeSync.ownerProfileId);
      localStorage.setItem("vortx.web.activeProfile.v1." + scope, second);
      const saved = await reload(viewer);
      assert.ok(saved.account.applySyncDoc(structuredClone(doc)));
      assert.equal(saved.profiles.activeProfileId(), second);
    } else assert.equal(warm.profiles.activeProfile().playbackOnly, true);
    const { query, account, store } = await reload(viewer);
    const detail = await import("../views/detail.ts" + query);
    const host = document.getElementById("detail-host");
    globalThis.plays = [];
    t.after(() => { validate.resolve(); old.resolve(); detail.closeDetail(); });
    const validation = account.ensureValidSession();
    await checking.promise;
    const accept = async () => { validate.resolve(); await validation; };
    if (!native && blocked === 1) await accept();
    await detail.openDetail(host, await store.loadInstalledAddons(), title.type, title.id);
    const press = film ? tick() : detail.handleDetailClick(host.querySelector("[data-action=open-episode]"));
    await started.promise;
    const retain = async () => detail.retainSyncedEpisode("series", series.id, await store.loadInstalledAddons());
    if (!native) {
      if (blocked === 2) {
        await accept();
        assert.equal(await retain(), true);
        await tick();
        assert.equal(reads, 2);
      }
      const cancelled = race === "Back" || race === "changed owner";
      if (race === "Back") await detail.handleDetailClick(host.querySelector("[data-action=close-episode]"));
      if (race === "changed owner") doc.vortx.profiles[0].id = "another";
      assert.ok(account.applySyncDoc(structuredClone(doc)));
      assert.equal(await retain(), !cancelled);
      old.resolve();
      await press;
      await tick();
      assert.equal(plays.length, 0, "confirmation never clicks Play");
      assert.equal(reads, cancelled ? 1 : blocked + 1);
      if (cancelled) return;
    } else await press;
    await detail.handleDetailClick(host.querySelector("[data-action=play-best]"));
    assert.equal(plays[0]?.url, row(1, blocked + 1).url, "never use the retired listing");
    const { url: playing, options } = plays[0];
    if (native) await accept();
    options.continuity.measured(1280, 720);
    options.onSourceOutcome(playing, { kind: "played", width: 1280, height: 720 });
    const changed = race === "changed native" || race === "changed film";
    if (changed) localStorage.setItem("vortx.web.activeProfile.v1." + scope, doc.nativeSync.ownerProfileId);
    if (native) assert.ok(account.applySyncDoc(structuredClone(doc)));
    await tick();
    const allowed = !changed;
    assert.equal(options.badSourceAutoRetry(), allowed, "repair permission follows only the confirmed viewer");
    assert.equal(options.directRecovery.current(), allowed, "the playing file keeps its retry through confirmation");
    if (film) return;
    assert.equal(options.systemNextAllowed(playing, true), allowed);
    options.onNextEpisode();
    await tick();
    assert.equal(next, allowed ? 1 : 0);
    assert.equal(plays[1]?.url, allowed ? row(2, 1).url : undefined);
  });
}

for (const first of ["before", "after", "seek", "revoked", "drawer", "clamped", "seeked", "legacy remote", "legacy PIN",
  "newer after seek", "legacy newer after seek", "offline", "offline secondary", "offline seek", "offline revoke",
  "offline changed selection", "offline changed binding"]) {
  test("Watch before the account arrives keeps the right episode position · " + first, async t => {
    const viewer = session();
    const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document;
    doc.nativeSync.scope = doc.nativeHostPreferences.scope = "account." + viewer.account.id;
    const owner = doc.nativeSync.ownerProfileId, resumeId = series.videos[0].id;
    const item = { id: series.id, name: series.name, type: series.type, resumeId };
    doc.nativeSync.watches[owner] = {
      log: { [resumeId]: { resume_at: 100, resume_ms: 125000, watched_at: 0, times_watched: 0, reset_at: 0, removed_at: 0 } },
      contexts: { [resumeId]: { metaId: item.id, videoId: resumeId, name: item.name, type: item.type,
        durationMs: 1500000, updatedAt: 100 } },
    };
    globalThis.localStorage = new Storage();
    globalThis.sessionStorage = new Storage();
    Object.defineProperty(globalThis, "navigator", { configurable: true, value: { onLine: true, locks: new Locks() } });
    globalThis.fetch = async () => Response.json({}, { status: 404 });
    t.mock.timers.enable({ apis: ["setTimeout"] });
    const legacy = first.startsWith("legacy"), protectedViewer = first === "legacy PIN";
    const incoming = legacy ? { vortx: { profiles: [{ id: "home", name: "Viewer", main: true, locked: protectedViewer,
      pinHash: protectedViewer ? "fixture-only" : "", settings: { isKids: false } }], updatedAt: 10 } } : doc;
    const warm = await reload(viewer);
    assert.ok(warm.account.applySyncDoc(structuredClone(incoming)));
    assert.equal(warm.store.cwPosition(resumeId), legacy ? 0 : 125);
    if (legacy) incoming.webProgress = { owner: [{ ...item, v: resumeId, t: 125, d: 1500, lastWatched: Date.now() - 60000 }] };
    if (protectedViewer) incoming.vortx.profiles[0].pinHash = "changed-fixture";
    const offline = first.startsWith("offline");
    if (offline) {
      const secondary = Object.keys(doc.nativeSync.profiles).find(id => id !== owner);
      if (first === "offline secondary") warm.profiles.setActiveProfile(secondary);
      warm.store.recordProgress(item, 140, 260, warm.store.captureProgressAdmission(item, true));
      assert.equal(warm.store.cwPosition(resumeId), 140);
      if (first === "offline changed selection") localStorage.setItem("vortx.web.activeProfile.v1." + doc.nativeSync.scope, secondary);
      if (first === "offline changed binding") {
        const key = [...localStorage.values.keys()].find(key => key.startsWith("vortx.web.cw.v1." + doc.nativeSync.scope + "."));
        localStorage.setItem(key + "changed", localStorage.getItem(key));
        localStorage.removeItem(key);
      }
    }

    const { account, store, query } = await reload(viewer);
    if (offline) {
      const expected = first.startsWith("offline changed") ? 0 : 140;
      const profile = store.homeProfile(viewer.account.id);
      assert.equal(store.cwPosition(resumeId), expected);
      assert.equal(store.continueWatching().find(row => row.resumeId === resumeId)?.position ?? 0, expected);
      assert.equal(profile.playbackHistory().find(row => row.resumeId === resumeId)?.position ?? 0, expected);
      assert.deepEqual(profile.history(), [], "playback cannot supply recommendations");
      assert.deepEqual(store.webProgressEntries(), [], "opening a browser cannot republish a local slot");
      if (!expected) return;
    } else assert.equal(store.cwPosition(resumeId), 0, "do not reveal unconfirmed progress");
    const player = await import("./player.ts" + query);
    t.after(() => player.close());
    Object.assign(window, { setInterval: () => 1, clearInterval() {} });
    document.body.innerHTML = '<div id="player" class="hidden"></div>';
    const create = document.createElement.bind(document);
    const video = Object.assign(create("video"), {
      duration: 1500, currentTime: 0, volume: 1, paused: false, ended: false, seeking: false, playbackRate: 1,
      readyState: 4, videoWidth: 1280, videoHeight: 720, buffered: { length: 0 }, textTracks: [],
      canPlayType: () => "", load() {}, async play() {}, pause() {},
    });
    document.createElement = tag => tag === "video" ? video : create(tag);
    const fire = name => video.dispatchEvent(new FakeEvent(name));
    let now = Date.now();
    t.mock.method(Date, "now", () => now);
    await player.play("https://media.invalid/e1.mp4", item.name, { item, episodeStart: first === "drawer" ? "drawer" : undefined });
    video.currentSrc = video.src;
    fire("loadedmetadata");
    fire("playing");
    const tickAt = (ms, at) => { now += ms; video.currentTime = at; fire("timeupdate"); };
    if (offline) {
      assert.equal(video.currentTime, 140);
      const seek = first === "offline seek";
      if (seek) {
        document.getElementById("pl-rew").dispatchEvent(new FakeEvent("click"));
        fire("seeked");
        assert.equal(video.currentTime, 130);
      } else tickAt(5000, 1);
      assert.equal(store.cwPosition(resumeId), seek ? 130 : 140);
      assert.deepEqual(store.webProgressEntries(), []);
      const revoked = first === "offline revoke";
      if (revoked) incoming.nativeSync.profiles[owner].profile.pin = "fixture-only";
      assert.equal(account.applySyncDoc(structuredClone(incoming)), !revoked);
      await tick();
      assert.equal(video.currentTime, revoked ? 1 : seek ? 130 : 140);
      tickAt(6000, seek ? 136 : 146);
      assert.equal(store.cwPosition(resumeId), revoked ? 0 : seek ? 136 : 146);
      return;
    }
    if (first === "after") now += 5000;
    else tickAt(5000, 5);
    assert.equal(store.cwPosition(resumeId), first === "after" ? 0 : 5);
    assert.deepEqual(store.webProgressEntries(), []);
    const newer = first.endsWith("newer after seek");
    if (first === "seek" || first === "clamped" || newer) {
      document.getElementById("pl-ff").dispatchEvent(new FakeEvent("click"));
      assert.equal(video.currentTime, 15);
      if (first === "clamped") video.currentTime = 6;
      fire("seeked");
    }
    if (newer) {
      if (legacy) incoming.webProgress.owner[0].lastWatched = now + 1000;
      else {
        const watch = doc.nativeSync.watches[owner];
        watch.log[resumeId].resume_at = watch.contexts[resumeId].updatedAt = Math.floor(now / 1000) + 1;
      }
    }
    if (first === "revoked") doc.nativeSync.profiles[owner].profile.pin = "fixture-only";
    now += 2000;
    assert.equal(account.applySyncDoc(structuredClone(incoming)), first !== "revoked");
    await tick();
    const revoked = first === "revoked";
    if (newer) {
      assert.equal(video.currentTime, 15, "the late account document must not move a confirmed viewer seek");
      assert.equal(store.webProgressEntries().find(row => row.v === resumeId)?.t, 125, "do not replay the provisional tick");
      tickAt(6000, 21);
      assert.equal(store.cwPosition(resumeId), 21);
      assert.equal(store.webProgressEntries().find(row => row.v === resumeId)?.t, 21);
      return;
    }
    const expected = first === "seek" ? 15 : 125;
    assert.equal(video.currentTime, revoked || protectedViewer ? 5 : expected);
    assert.equal(store.cwPosition(resumeId), revoked ? 0 : expected);
    if (first === "seek") return;
    if (first === "seeked") fire("seeked");
    tickAt(3000, 10);
    assert.equal(store.cwPosition(resumeId), revoked ? 0 : 125, "an old clock sample must not replace the saved place");
    assert.equal(store.webProgressEntries().find(row => row.v === resumeId)?.t, revoked ? undefined : 125);
    if (revoked || protectedViewer) return;
    video.currentTime = 125;
    fire("seeked");
    tickAt(6000, 131);
    assert.equal(store.webProgressEntries().find(row => row.v === resumeId)?.t, 131);
  });
}
