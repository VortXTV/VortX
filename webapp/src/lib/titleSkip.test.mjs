import { test } from "node:test";
import assert from "node:assert/strict";
import { Storage, session } from "./auth-adoption.fixtures.mjs";

globalThis.sessionStorage = new Storage();
globalThis.localStorage = new Storage();
globalThis.window = new EventTarget();
const { activeProfile, seriesLocalKey, forgetAccountSeriesData } = await import("./profiles.ts");
const { viewerLocal } = await import("./viewerLocal.ts");
const owner = activeProfile();

test("a new binding or data generation cannot inherit another viewer's title preferences", () => {
  const key = (s, binding) => seriesLocalKey("title-skips", s, "synthetic", binding);
  const own = key(session("a"), "one"), other = key(session("b"), "one"), guest = key(null);
  assert.notEqual(own, key(session("a"), "two"));
  assert.notEqual(own, key(session("a", 9), "one"));
  for (const k of [own, other, guest]) localStorage.setItem(k, "saved");
  forgetAccountSeriesData("A");
  assert.equal(localStorage.getItem(own), null);
  for (const k of [other, guest]) assert.equal(localStorage.getItem(k), "saved");
  assert.equal(viewerLocal("title-skips").key, seriesLocalKey("title-skips", null, owner.id));
});

test("a positive unrestricted viewer is required to read title settings, even before a storage event", () => {
  const viewer = viewerLocal("title-skips");
  const slot = "vortx.web.profiles.v1", saved = localStorage.getItem(slot);
  try {
    for (const flag of ["kids", "restricted"]) {
      localStorage.setItem(slot, JSON.stringify([{ ...owner, [flag]: true }]));
      assert.equal(viewer.current(), false);
      assert.equal(viewerLocal("title-skips"), null);
    }
  } finally { localStorage.setItem(slot, saved); }
});

test("the selected film or projected episode must match and cannot be rebound in place", async () => {
  const { titleSkipTarget } = await import("./titleSkip.ts");
  const item = { type: "series", id: "tmdb:tv:214", resumeId: "opaque-episode" };
  const episode = { id: item.resumeId, season: 1, episode: 2 };
  const rows = [episode];
  const browse = { item, episode, current: () => true, episodes: () => rows };
  const target = titleSkipTarget(item, browse);
  assert.ok(target.current());
  episode.season = 0;
  assert.equal(target.current(), false);
  rows.push({ ...episode });
  assert.equal(titleSkipTarget(item, browse)?.current() ?? false, false);
  rows.pop();
  for (const id of ["tt1234567:0:2", "tmdb:tv:214:1:2", "magnet:?xt=opaque", ""]) {
    const swapped = { ...episode, id };
    assert.equal(titleSkipTarget({ ...item, resumeId: id }, { ...browse, episode: swapped, episodes: () => [swapped] }), undefined);
  }
  for (const id of ["tmdb:movie:214", "tt1234567", "kitsu:5"]) {
    const film = { id, type: "movie" };
    assert.ok(titleSkipTarget(film, { item: film, current: () => true }).current());
    assert.equal(titleSkipTarget({ ...film, resumeId: "other" }, { item: film, current: () => true }), undefined);
  }
});

test("a malformed action never writes raw metadata, and switching at the read boundary cannot disclose preferences", async () => {
  const { inheritedSkips, titleSkipStore } = await import("./titleSkip.ts");
  let current = true;
  const settings = titleSkipStore({ type: "movie", canonical: "tt1234567", current: () => current }, () => true);
  assert.ok(settings.read());
  assert.equal(settings.save({ ...inheritedSkips, intro: "auto", source: "never-persist" }), false);
  assert.equal(localStorage.getItem(settings.key), null);
  try {
    localStorage.fault = (op, key) => { if (op === "get" && key === settings.key) current = false; };
    assert.equal(settings.read(), undefined);
  } finally { localStorage.fault = undefined; localStorage.removeItem(settings.key); }
});

test("an account profile that becomes restricted loses saved title choices even if its binding is later reused", async () => {
  const profiles = await import("./profiles.ts");
  const store = await import("./store.ts");
  const vault = await import("./vault.ts");
  const { seedOwned, storageEvent } = await import("./auth-adoption.fixtures.mjs");
  const { titleSkipStore, inheritedSkips } = await import("./titleSkip.ts");
  vault.startSessionAuthority();
  const account = session("synthetic-viewer");
  seedOwned(account);
  storageEvent();
  const scope = "account.synthetic-viewer";
  const install = restricted => {
    const row = { id: "synthetic-profile", name: "Viewer", binding: "opaque", look: {}, restricted };
    profiles.setNativeProfiles(scope, [row]);
    store.setNativeAccountProjection({ scope, profiles: [row] });
  };
  const target = { type: "movie", canonical: "tt1234567", current: () => true };
  try {
    install(false);
    const choices = titleSkipStore(target, () => true);
    assert.ok(choices?.read());
    assert.ok(choices.save({ ...inheritedSkips, intro: "auto" }));
    install(true);
    assert.equal(choices.read(), undefined);
    assert.equal(localStorage.getItem(choices.key), null);
    install(false);
    assert.equal(titleSkipStore(target, () => true).read().policy.intro, "inherit");
    for (const blockWrite of [false, true]) {
      const next = titleSkipStore(target, () => true);
      assert.ok(next.read());
      assert.ok(next.save({ ...inheritedSkips, intro: "auto" }));
      localStorage.fault = (op, key) => {
        if (key === next.key && (op === "before-remove" || blockWrite && op === "before-set")) throw Error("denied");
      };
      install(true);
      assert.equal(next.read(), undefined);
      install(false);
      assert.notEqual(titleSkipStore(target, () => true)?.read()?.policy?.intro, "auto");
      localStorage.fault = undefined;
      install(false);
      assert.equal(titleSkipStore(target, () => true).read().policy.intro, "inherit");
    }
  } finally {
    localStorage.fault = undefined;
    profiles.setNativeProfiles("", null);
    store.setNativeAccountProjection(null);
  }
});
