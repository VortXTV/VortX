import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { setMaxListeners } from "node:events";
import { deferred, Locks, seedOwned, session, Storage } from "./auth-adoption.fixtures.mjs";
import { createFakeDom } from "./fixtures/fakeDom.mjs";
import { namedRow, series, tick } from "./continuePlayback.fixtures.mjs";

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

for (const race of ["pending PIN", "both replies", "Back", "changed owner", "before frame", "changed native"]) {
  test("startup keeps only this explicit episode · " + race, { timeout: 10000 }, async t => {
    const native = race === "before frame" || race === "changed native";
    const viewer = session(), url = "https://fixture.invalid/manifest.json";
    const manifest = { id: "installed", name: "Installed", version: "1.0.0", types: ["series"], resources: ["meta","stream"], catalogs: [] };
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
    const row = (n, slot) => namedRow(true, slot, "Seaside.S01E0" + n);
    globalThis.fetch = async input => {
      const { hostname, pathname } = new URL(String(input));
      if (pathname === "/v1/auth/me") {
        checking.resolve();
        await validate.promise;
        return Response.json({ account: viewer.account });
      }
      if (pathname === "/manifest.json") return Response.json(hostname === "fixture.invalid" ? manifest :
        { ...manifest, id: "metadata", resources: ["meta"] });
      if (pathname.includes("/meta/")) return Response.json({ meta: series });
      if (pathname.includes("/stream/") && hostname === "fixture.invalid") {
        const n = Number(decodeURIComponent(pathname).match(/:(\d+)\.json$/)?.[1]);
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
    await detail.openDetail(host, await store.loadInstalledAddons(), "series", series.id);
    const press = detail.handleDetailClick(host.querySelector("[data-action=open-episode]"));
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
    if (race === "changed native") localStorage.setItem("vortx.web.activeProfile.v1." + scope, doc.nativeSync.ownerProfileId);
    if (native) assert.ok(account.applySyncDoc(structuredClone(doc)));
    await tick();
    const allowed = race !== "changed native";
    assert.equal(options.systemNextAllowed(playing, true), allowed);
    options.onNextEpisode();
    await tick();
    assert.equal(next, allowed ? 1 : 0);
    assert.equal(plays[1]?.url, allowed ? row(2, 1).url : undefined);
  });
}
