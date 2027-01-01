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
  "offline changed selection", "offline changed binding", "leave ahead", "legacy leave ahead",
  "leave hidden", "legacy leave hidden", "leave full", "legacy leave full", "leave pagehide", "legacy leave pagehide", "legacy PIN leave"]) {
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
    const legacy = first.startsWith("legacy"), protectedViewer = first.startsWith("legacy PIN");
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
    if (first.includes("leave")) {
      const lockedMain = /PIN/.test(first);
      const hidden = first.endsWith("hidden");
      const exit = hidden || first.endsWith("pagehide");
      const refused = first.endsWith("full");
      if (refused) {
        const write = localStorage.setItem.bind(localStorage);
        t.mock.method(localStorage, "setItem", (key, value) => {
          if (key.startsWith("vortx.web.waiting-progress.")) throw new Error("full");
          write(key, value);
        });
      }
      const advanced = first.endsWith("ahead");
      tickAt(5000, 113);
      video.currentTime = 116;
      if (refused) {
        assert.equal(store.cwPosition(resumeId), 113);
        player.close();
        assert.equal(store.cwPosition(resumeId), 116, "closing keeps the in-memory spot");
        assert.deepEqual(store.webProgressEntries(), []);
        return;
      }
      if (hidden) {
        const prior = Object.getOwnPropertyDescriptor(document, "visibilityState");
        try {
          Object.defineProperty(document, "visibilityState", { configurable: true, value: "hidden" });
          document.dispatchEvent(new FakeEvent("visibilitychange"));
        } finally {
          if (prior) Object.defineProperty(document, "visibilityState", prior);
          else delete document.visibilityState;
        }
      } else if (exit) window.dispatchEvent(new Event("pagehide"));
      // Capture storage before Back can help either lifecycle event.
      const snapshot = localStorage.getItem.bind(localStorage);
      const keys = Array.from({ length: localStorage.length }, (_, i) => localStorage.key(i));
      const copy = keys.map(key => [key, snapshot(key)]);
      player.close();
      if (exit) {
        globalThis.localStorage = new Storage();
        for (const [key, value] of copy) localStorage.setItem(key, value);
      }
      const back = await reload(viewer);
      const wanted = lockedMain ? 0 : 116;
      assert.equal(back.store.cwPosition(resumeId), wanted, "remember only the admitted browser viewer");
      assert.equal(back.store.homeProfile(viewer.account.id).playbackHistory()[0]?.position ?? 0, wanted);
      assert.deepEqual(back.store.webProgressEntries(), [], "no upload before the account reply");
      if (lockedMain) return;
      if (!advanced) {
        if (legacy) incoming.webProgress.owner[0].t = 80;
        else doc.nativeSync.watches[owner].log[resumeId].resume_ms = 80000;
      }
      assert.equal(back.account.applySyncDoc(structuredClone(incoming)), true);
      await tick();
      assert.equal(back.store.cwPosition(resumeId), advanced ? 125 : 116);
      assert.equal(back.store.webProgressEntries().find(row => row.v === resumeId)?.t, advanced ? 125 : 80);
      back.store.clearProgress(item.id, item.type);
      assert.equal((await reload(viewer)).store.cwPosition(resumeId), 0);
      return;
    }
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
    // A clamped skip still counts as interaction but cannot replace the higher saved position.
    assert.equal(video.currentTime, revoked || protectedViewer ? 5 : first === "clamped" ? 6 : expected);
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

// Returning viewers use the last admitted local selection until the account answers.
async function savedViewer(t, kind, film = false, kids = false) {
  const viewer = session(), second = kind === "second";
  const item = film ? { ...movie, resumeId: movie.id } :
    { id: series.id, type: series.type, name: series.name, resumeId: series.videos[2].id };
  const row = (id, main, isKids) => ({ id, name: id, main, locked: false, pinHash: "",
    settings: { isKids, playback: { audioLang: "en" } } });
  const profiles = [row("primary", true, !second && kids)];
  if (second) profiles.push(row("secondary", false, kids));
  const native = kind === "native";
  const doc = native ? JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).cases[0].document
    : kind === "web" ? { addons: [] } : { vortx: { profiles, updatedAt: 10 } };
  if (native) doc.nativeSync.scope = doc.nativeHostPreferences.scope = "account." + viewer.account.id;
  if (kind === "app" || second) doc.vortx.roster = profiles.map(p =>
    ({ id: p.id, name: p.name, main: p.main, pin: p.pinHash, isKids: p.settings.isKids }));
  globalThis.localStorage = new Storage();
  globalThis.sessionStorage = new Storage();
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { onLine: true, locks: new Locks() } });
  globalThis.fetch = async () => Response.json({}, { status: 503 });
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  const advance = ms => { now += ms; };
  const apply = realm => assert.ok(realm.account.applySyncDoc(structuredClone(doc)));
  const answer = (at, atTime = now) => {
    if (native) {
      const id = item.resumeId, atSec = Math.floor(atTime / 1000);
      doc.nativeSync.watches[doc.nativeSync.ownerProfileId] = {
        log: { [id]: { resume_at: atSec, resume_ms: at * 1000, watched_at: 0, times_watched: 0, reset_at: 0, removed_at: 0 } },
        contexts: { [id]: { metaId: item.id, videoId: id, name: item.name, type: item.type, durationMs: 260000, updatedAt: atSec } },
      };
      return;
    }
    const saved = [{ ...item, v: item.resumeId, t: at, d: 260, lastWatched: atTime }];
    doc.webProgress = second ? { byProfile: { secondary: saved } } : { owner: saved };
  };
  const warm = await reload(viewer);
  apply(warm);
  if (second) warm.profiles.setActiveProfile("secondary");
  assert.equal(warm.profiles.activeProfile().kids === true, kids);
  const start = async () => {
    const next = await reload(viewer);
    if (!native) assert.equal(next.profiles.activeProfileId(), warm.profiles.activeProfileId());
    return next;
  };
  return { item, warm, apply, answer, advance, start, doc, viewer };
}

async function openingVideo(t, realm, item, failure, options) {
  const player = await import("./player.ts" + realm.query);
  t.after(() => player.close());
  Object.assign(window, { setInterval: () => 1, clearInterval() {} });
  document.body.innerHTML = '<div id="player" class="hidden"></div>';
  const create = document.createElement.bind(document);
  const makeVideo = () => Object.assign(create("video"), {
    duration: 260, currentTime: 0, volume: 1, paused: false, ended: false, seeking: false, playbackRate: 1,
    readyState: 4, videoWidth: 1280, videoHeight: 720, buffered: { length: 0 }, textTracks: [],
    canPlayType: () => "", load() {}, async play() {}, pause() {},
  });
  let video;
  document.createElement = tag => tag === "video" ? video = makeVideo() : create(tag);
  const fire = name => video.dispatchEvent(new FakeEvent(name));
  const files = ["https://media.invalid/file.mp4", "https://media.invalid/copy.mp4"];
  await player.play(files[0], item.name, { item, fallbacks: failure ? files : undefined, ...options });
  if (failure) {
    const failed = video;
    if (failure === "playing") {
      video.currentSrc = video.src;
      fire("loadedmetadata");
      fire("playing");
      video.currentTime = 2;
      fire("timeupdate");
    }
    fire("error");
    await tick();
    assert.notEqual(video, failed);
    assert.equal(video.src, files[1]);
  }
  video.currentSrc = video.src;
  fire("loadedmetadata");
  fire("playing");
  return { player, video, fire };
}

// A switch retires the old Detail selection before the next play mounts.
for (const kind of ["app", "legacy", "second", "web", "native"]) {
  for (const action of ["Next", "drawer", "end"]) {
    test("the first account reply during E3 keeps the E2 handoff · " + kind + " " + action, async t => {
      const f = await savedViewer(t, kind), play = await f.start();
      const first = { ...f.item, resumeId: series.videos[1].id };
      let current = true, picked;
      const select = episode => { current = false; picked = episode.id; };
      const { video, player, fire } = await openingVideo(t, play, first, undefined, {
        continuity: { current: () => current, minimumHeight: null, minimumFloor: null, automatic: () => true,
          measured() {}, audioChanged() {}, choose: () => assert.fail("unexpected source choice") },
        onNextEpisode: () => select(series.videos[2]),
        browse: { item: series, episode: series.videos[1], episodes: () => series.videos, current: () => current,
          sources: () => [], watched: () => new Set(), related: async () => [], metadataKey: () => "", play: select },
      });
      f.advance(104000);
      video.currentTime = 104;
      fire("timeupdate");
      f.advance(3000);
      video.currentTime = 107;
      const host = document.getElementById("player");
      if (action === "end") {
        Object.assign(video, { currentTime: video.duration, ended: true });
        fire("ended");
      } else if (action === "drawer") {
        const element = Object.getPrototypeOf(host);
        element.append = function (...nodes) { for (const node of nodes) this.appendChild(node); };
        element.replaceChildren = function (...nodes) { this.textContent = ""; this.append(...nodes); };
        host.querySelector("#pl-browse").click();
        const card = host.querySelectorAll(".pb-episode")[2];
        card.onclick();
        if (card.isConnected) card.onclick();
      } else host.querySelector("#pl-next").click();
      assert.equal(picked, f.item.resumeId);
      assert.deepEqual(play.store.webProgressEntries(), []);
      await player.play("https://media.invalid/e3.mp4", series.name, { item: f.item, episodeStart: action === "drawer" ? "drawer" : "next" });
      const third = host.querySelector("video");
      assert.notEqual(video, third);
      third.currentSrc = third.src;
      fire("loadedmetadata");
      fire("playing");
      f.advance(8000);
      third.currentTime = 8;
      fire("timeupdate");
      f.apply(play);
      await tick();
      f.advance(6000);
      third.currentTime = 14;
      fire("timeupdate");
      player.close();
      const expected = action === "end" ? 0 : 107;
      assert.equal(play.store.cwPosition(f.item.resumeId), 14, "E3 can still save after confirmation");
      assert.equal(play.store.webProgressEntries().some(row => row.v === first.resumeId), false, "no E2 upload");
      const back = await f.start();
      f.apply(back);
      assert.equal(back.store.cwPosition(f.item.resumeId), 14);
      assert.equal(back.store.cwPosition(first.resumeId), expected, "E2 on reload");
      assert.equal(back.store.completedEpisodeIds(first.id, [first.resumeId]).has(first.resumeId), action === "end");
    });
  }
  for (const scenario of ["no spot", "saved here", "TV further on"]) {
    test("a pause before the account replies saves once, keeping any later TV spot · " + kind + " " + scenario, async t => {
      const f = await savedViewer(t, kind), { item } = f;
      if (scenario !== "no spot") {
        f.warm.store.recordProgress(item, 39, 260, f.warm.store.captureProgressAdmission(item, true));
        for (const key of localStorage.values.keys()) if (key.startsWith("vortx.web.sync-intents.")) localStorage.removeItem(key);
        f.advance(5000);
      }
      const play = await f.start();
      const { video, player, fire } = await openingVideo(t, play, item);
      fire("seeked");
      f.advance(105000);
      video.currentTime = 105;
      fire("timeupdate");
      f.advance(3000);
      video.currentTime = 108;
      video.paused = true;
      fire("pause");
      const uploaded = () => play.store.webProgressEntries().find(row => row.v === item.resumeId);
      assert.notEqual(uploaded()?.t, 108, "the viewer is still unconfirmed");
      f.advance(80000);
      const expected = scenario === "TV further on" ? 200 : 108;
      if (expected === 200) f.answer(expected);
      f.apply(play);
      await tick();
      assert.equal(play.store.cwPosition(item.resumeId), expected);
      const first = uploaded();
      assert.equal(first?.t, expected, "saved at confirmation, before leaving");
      f.advance(7200000);
      window.dispatchEvent(new Event("vortx:playback-viewer-checked"));
      window.dispatchEvent(new Event("pagehide"));
      player.close();
      assert.deepEqual(uploaded(), first, "leaving hours later does not refresh the time");
      const back = await f.start();
      f.apply(back);
      assert.equal(back.store.cwPosition(item.resumeId), expected);
    });
  }
  for (const button of ["pl-rew", "pl-ff"]) {
    test("the last settled jump while paused survives a late viewer reply · " + kind + " " + button, async t => {
      const f = await savedViewer(t, kind), play = await f.start();
      const { video, player, fire } = await openingVideo(t, play, f.item);
      f.advance(100000);
      video.currentTime = 100;
      fire("timeupdate");
      video.paused = true;
      fire("pause");
      f.advance(1000);
      document.getElementById(button).dispatchEvent(new FakeEvent("click"));
      fire("seeked");
      const position = video.currentTime;
      assert.ok(button === "pl-rew" ? position < 100 : position > 100);
      f.advance(70000);
      f.apply(play);
      await tick();
      const uploaded = () => play.store.webProgressEntries().find(row => row.v === f.item.resumeId);
      assert.equal(uploaded()?.t, position);
      f.advance(1800000);
      if (button === "pl-ff") window.dispatchEvent(new Event("pagehide"));
      player.close();
      const back = await f.start();
      f.apply(back);
      assert.equal(back.store.cwPosition(f.item.resumeId), position);
    });
  }
  test("a silent account keeps the starting clock and the advanced spot · " + kind, async t => {
    const f = await savedViewer(t, kind);
    const { item } = f;
    f.warm.store.recordProgress(item, 39, 260, f.warm.store.captureProgressAdmission(item, true));
    // The previous play was already acknowledged. A queued native upload
    // would take precedence over the TV response for a different reason.
    for (const key of localStorage.values.keys()) if (key.startsWith("vortx.web.sync-intents.")) localStorage.removeItem(key);
    const original = f.warm.store.continueWatching().find(row => row.resumeId === item.resumeId);
    f.advance(5000);
    const play = await f.start();
    const { video, player, fire } = await openingVideo(t, play, item);
    assert.equal(video.currentTime, 39);
    fire("seeked");
    f.advance(51000);
    video.currentTime = 90;
    fire("timeupdate");
    f.advance(3000);
    video.currentTime = 93;
    window.dispatchEvent(new Event("pagehide"));
    video.currentTime = 81; // A stale decoder sample must not undo the later spot.
    player.close();
    const back = await f.start();
    assert.equal(back.store.cwPosition(item.resumeId), 93);
    assert.equal(back.store.continueWatching().find(row => row.resumeId === item.resumeId).updatedAt, original.updatedAt);
    assert.equal(back.store.webProgressEntries().find(row => row.v === item.resumeId)?.t, kind === "native" ? undefined : 39);
    f.answer(130, original.updatedAt + 5000);
    f.apply(back);
    assert.equal(back.store.cwPosition(item.resumeId), 130);
  });
  test("an episode finished before the account replies keeps its mark and Up next · " + kind, async t => {
    const f = await savedViewer(t, kind);
    const { item } = f, next = series.id + ":1:4", file = "a".repeat(64);
    f.warm.store.recordProgress(item, 39, 260, f.warm.store.captureProgressAdmission(item, true));
    f.advance(5000);
    const play = await f.start();
    const { video, player, fire } = await openingVideo(t, play, item, undefined, {
      nextAfterFinish: () => next, continueSource: () => file,
    });
    fire("seeked");
    f.advance(221000);
    Object.assign(video, { currentTime: video.duration, ended: true });
    fire("ended");
    player.close();
    const check = ({ store }) => {
      assert.equal(store.completedEpisodeIds(item.id, [item.resumeId]).has(item.resumeId), true, "watched");
      assert.equal(store.cwPosition(item.resumeId), 0);
      assert.equal(store.continueWatching().find(row => row.id === item.id)?.upNextAfter, item.resumeId);
      assert.equal(store.cwSource(item.type, item.id, next), undefined);
      assert.equal(store.cwSource(item.type, item.id, next, previous => previous === item.resumeId), file);
      assert.deepEqual(store.webProgressTombstones(), []);
      assert.equal(store.webProgressEntries().some(row => row.v === next), false);
    };
    check(play);
    const back = await f.start();
    check(back);
    f.apply(back);
    check(back);
    f.advance(5000);
    const third = { ...item, resumeId: next };
    back.store.recordProgress(third, 35, 260, back.store.captureProgressAdmission(third, true));
    assert.equal(back.store.continueWatching().find(row => row.id === item.id)?.position, 35);
    assert.equal(back.store.completedEpisodeIds(item.id, [item.resumeId]).has(item.resumeId), true);
  });
}

for (const [kind, film, after, elapsed] of [
  ["app", false, false, 20], ["app", true, false, 60], ["legacy", true, false, 20],
  ["app", false, true, 20], ["legacy", true, true, 60],
  ["app", false, false, 116], ["legacy", false, false, 116], ["second", false, false, 116],
  ["web", false, false, 116], ["app", true, false, 116], ["app", false, true, 116], ["legacy", false, true, 116],
]) {
  test("Back before sync keeps a new local spot · " + [kind, film ? "film" : "E3", after, elapsed].join(" "), async t => {
    const f = await savedViewer(t, kind, film), play = await f.start();
    const { video, player, fire } = await openingVideo(t, play, f.item);
    f.advance(5000);
    video.currentTime = elapsed - 3;
    fire("timeupdate");
    video.currentTime = elapsed;
    player.close();
    if (after) {
      f.advance(2000);
      f.apply(play);
      await tick();
      f.advance(12000);
    }
    const back = await f.start();
    assert.equal(back.store.cwPosition(f.item.resumeId), elapsed);
    assert.equal(back.store.continueWatching().find(row => row.resumeId === f.item.resumeId)?.position, elapsed);
    assert.deepEqual(back.store.homeProfile(f.viewer.account.id).history(), []);
    assert.deepEqual(back.store.webProgressEntries(), []);
    f.apply(back);
    assert.equal(back.store.cwPosition(f.item.resumeId), elapsed);
    assert.deepEqual(back.store.webProgressEntries(), [], "the local fallback cannot upload a play");
  });
}

for (const kind of ["app", "legacy", "second"]) {
  for (const childFirst of [false, true]) {
    test("a role change keeps separate positions · " + kind + " child first " + childFirst, async t => {
      const f = await savedViewer(t, kind, false, childFirst);
      const save = (realm, at) => {
        realm.store.recordProgress(f.item, at, 260, realm.store.captureProgressAdmission(f.item, true));
        assert.equal(realm.store.cwPosition(f.item.resumeId), at);
        f.answer(at);
        f.advance(1000);
      };
      const swap = async (kids, expected) => {
        const slot = kind === "second" ? 1 : 0;
        f.doc.vortx.profiles[slot].settings.isKids = kids;
        if (f.doc.vortx.roster) f.doc.vortx.roster[slot].isKids = kids;
        const next = await f.start();
        f.apply(next);
        assert.equal(!!next.profiles.activeProfile().kids, kids);
        assert.equal(next.store.cwPosition(f.item.resumeId), expected);
        if (kids) {
          assert.deepEqual(next.store.continueWatching(), []);
          assert.deepEqual(next.store.webProgressEntries(), []);
        }
        return next;
      };
      save(f.warm, 110);
      const other = await swap(!childFirst, 0);
      save(other, 60);
      await swap(childFirst, 110);
      f.answer(130);
      await swap(childFirst, 130);
    });
  }
}

for (const [kind, film, elapsed, action] of [
  ["app", false, 2], ["app", true, 6], ["legacy", false, 29], ["legacy", true, 31],
  ["second", false, 30], ["app", false, 6, "click"], ["legacy", true, 6, "rewind"],
  ["app", false, 6, "offline"],
]) {
  test("an older spot here yields to the TV · " + [kind, film ? "film" : "E3", elapsed, action].join(" "), async t => {
    const f = await savedViewer(t, kind, film);
    f.warm.store.recordProgress(f.item, 39, 260, f.warm.store.captureProgressAdmission(f.item, true));
    f.advance(5000);
    f.answer(130);
    const play = await f.start();
    const { video, player, fire } = await openingVideo(t, play, f.item);
    assert.equal(video.currentTime, 39);
    fire("seeked");
    f.advance(elapsed * 1000);
    video.currentTime = 39 + elapsed;
    fire("timeupdate");
    if (action === "click" || action === "rewind") document.getElementById("player").dispatchEvent(new FakeEvent("click"));
    if (action === "offline") {
      player.close();
      const back = await f.start();
      assert.equal(back.store.cwPosition(f.item.resumeId), 45);
      f.apply(back);
      assert.equal(back.store.cwPosition(f.item.resumeId), 130);
      return;
    }
    f.apply(play);
    await tick();
    const early = elapsed <= 30 && !action;
    assert.equal(video.currentTime, early ? 130 : 39 + elapsed);
    assert.equal(play.store.cwPosition(f.item.resumeId), 130);
    if (action === "rewind") {
      document.getElementById("pl-rew").dispatchEvent(new FakeEvent("click"));
      fire("seeked");
      assert.equal(play.store.cwPosition(f.item.resumeId), 35);
      return;
    }
    f.advance(6000);
    video.currentTime = 50 + elapsed;
    fire("timeupdate");
    assert.equal(play.store.cwPosition(f.item.resumeId), 130);
    f.advance(6000);
    video.currentTime = 135;
    fire("timeupdate");
    assert.equal(play.store.cwPosition(f.item.resumeId), 135);
  });
}

for (const [kind, failure] of [["native", "dead"], ["app", "dead"], ["app", "playing"]]) {
  test("the account answers after the first file failed · " + kind + " " + failure, async t => {
    const f = await savedViewer(t, kind, kind === "app");
    f.answer(100);
    const play = await f.start();
    const { video, fire } = await openingVideo(t, play, f.item, failure);
    const before = failure === "dead" ? 6 : 12;
    f.advance(before * 1000);
    video.currentTime = before;
    fire("timeupdate");
    f.apply(play);
    await tick();
    assert.equal(video.currentTime, failure === "dead" ? 100 : before);
    f.advance(10000);
    video.currentTime = before + 10;
    fire("timeupdate");
    assert.equal(play.store.cwPosition(f.item.resumeId), 100);
  });
}

for (const [kind, film, change] of [
  ["app", false], ["app", true], ["legacy", false], ["legacy", true], ["second", false],
  ["legacy", false, "received"], ["app", false, "previous file"], ["app", true, "during"],
  ["app", false, "new PIN"], ["legacy", true, "new main"], ["second", false, "switch"],
  ["app", false, "position"], ["legacy", true, "account"], ["app", false, "binding"],
]) {
  test("Home before sync requires the last acknowledged play · " + [kind, film, change].join(" "), async t => {
    const f = await savedViewer(t, kind, film), meta = film ? movie : series;
    const transportUrl = "https://fixture.invalid/manifest.json";
    const manifest = { id: "demo", name: "Installed", version: "1.0.0", resources: ["meta", "stream"], types: [meta.type], catalogs: [] };
    localStorage.setItem("vortx.web.addons.v1", JSON.stringify([transportUrl]));
    f.doc.vortx.addons = [{ transportUrl }];
    f.apply(f.warm);
    const old = change === "previous file";
    if (change === "received") {
      f.answer(39);
      f.apply(f.warm);
    } else f.warm.store.recordProgress(f.item, 39, 260, f.warm.store.captureProgressAdmission(f.item, true),
      old ? "a".repeat(64) : undefined);
    for (const key of localStorage.values.keys()) {
      if (old && key.startsWith("vortx.web.continue-ack.")) localStorage.removeItem(key);
    }
    assert.equal(f.warm.store.cwPosition(f.item.resumeId), 39);
    if (change === "position") {
      const key = "vortx.web.cw.v1";
      const rows = JSON.parse(localStorage.getItem(key));
      rows[0].position++;
      localStorage.setItem(key, JSON.stringify(rows));
    }
    if (change === "binding") {
      const key = "vortx.web.profiles.v1";
      const roster = JSON.parse(localStorage.getItem(key));
      roster[0].recommendationSlot = "a".repeat(64);
      localStorage.setItem(key, JSON.stringify(roster));
    }
    const viewer = change === "account" ? session("another") : f.viewer;
    const { query, store, account, profiles } = await reload(viewer);
    const profile = store.homeProfile(viewer.account.id);
    assert.deepEqual(profile?.history() ?? [], [], "no recommendations before confirmation");
    if (["position", "account", "binding"].includes(change)) {
      assert.deepEqual(profile?.playbackHistory() ?? [], []);
      return;
    }
    if (old) {
      assert.equal(store.cwSource(meta.type, meta.id, f.item.resumeId), "a".repeat(64));
      assert.equal(profile.playbackHistory()[0].position, 39);
      return;
    }
    const board = await import("../views/board.ts" + query);
    const detail = await import("../views/detail.ts" + query);
    document.body.innerHTML = '<main id="main"></main><div id="detail-host"></div>';
    const main = document.getElementById("main"), host = document.getElementById("detail-host");
    location.hash = "#/";
    location.href = location.origin + "/#/";
    globalThis.plays = [];
    const revoked = ["new PIN", "new main", "switch"].includes(change);
    let delivered = false;
    const row = namedRow(!film, 1, film ? "River.2024" : "Seaside.S01E03");
    globalThis.fetch = async input => {
      const { pathname } = new URL(input);
      if (pathname === "/manifest.json") return Response.json(manifest);
      if (pathname.includes("/meta/")) return Response.json({ meta });
      if (pathname.includes("/stream/")) {
        if ((change === "during" || revoked) && !delivered) {
          delivered = true;
          if (change === "new PIN") {
            Object.assign(f.doc.vortx.profiles[0], { locked: true, pinHash: "fixture-only" });
            f.doc.vortx.roster[0].pin = "fixture-only";
          }
          if (change === "new main") f.doc.vortx.profiles[0].id = "another";
          if (change === "switch") profiles.setActiveProfile(profiles.profiles()[0].id);
          f.apply({ account });
        }
        return Response.json({ streams: [row] });
      }
      return Response.json({}, { status: 503 });
    };
    const addons = [{ transportUrl, manifest }];
    const order = board.renderBoardShell(main, addons);
    t.after(() => { board.disposeFeatured(); detail.closeDetail(); });
    let opening;
    await board.loadBoard(addons, order, visit => {
      location.hash = "#/detail/" + meta.type + "/" + meta.id;
      opening = detail.openDetail(host, addons, meta.type, meta.id, undefined, undefined, undefined, undefined, visit);
    });
    const link = document.getElementById("home-viewing").querySelector("a.poster");
    assert.ok(link);
    link.querySelector(".poster-name").dispatchEvent(new FakeEvent("click", { bubbles: true, button: 0 }));
    await opening;
    await tick();
    if (change === "during" || revoked) assert.equal(delivered, true, "answer during the first file lookup");
    if (revoked) {
      assert.equal(plays.length, 0);
      return;
    }
    assert.equal(plays.length, 1);
    assert.equal(plays[0].url, row.url);
    assert.equal(plays[0].options.continuity.requiredStart, 39);
    assert.equal(plays[0].options.item.resumeId ?? meta.id, f.item.resumeId);
  });
}

for (const kind of ["app", "legacy", "second", "web"]) {
  test("leaving a new film before sync cannot hide a series file or its successor · " + kind, async t => {
    const f = await savedViewer(t, kind);
    const source = "a".repeat(64), episode = f.item.resumeId, next = series.id + ":1:4";
    f.warm.store.recordProgress(f.item, 80, 260, f.warm.store.captureProgressAdmission(f.item, true), source);
    assert.equal(f.warm.store.cwSource(series.type, series.id, episode), source);
    f.answer(80);
    const play = await f.start();
    const { video, player, fire } = await openingVideo(t, play, movie);
    f.advance(2000);
    video.currentTime = 2;
    fire("timeupdate");
    player.close();
    f.advance(4000);
    f.apply(play);
    await tick();
    const { store } = play;
    assert.equal(store.cwSource(series.type, series.id, episode), source, "Resume must keep last night's release");
    const admit = store.captureProgressAdmission(f.item, true);
    f.advance(1000);
    store.recordProgress(f.item, 260, 260, admit, source, () => next);
    assert.equal(store.continueWatching().find(row => row.resumeId === next)?.upNextAfter, episode);
    assert.equal(store.cwSource(series.type, series.id, next, previous => previous === episode), source);
    assert.equal(store.cwPosition(movie.id), 2);
  });
}
