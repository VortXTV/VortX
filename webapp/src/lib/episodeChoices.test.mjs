import { test } from "node:test";
import assert from "node:assert/strict";
import { Storage, session } from "./auth-adoption.fixtures.mjs";

globalThis.sessionStorage = new Storage();
globalThis.localStorage = new Storage();
globalThis.window = new EventTarget();

const { episodeChoices, episodeSequence } = await import("./episodeChoices.ts");
const { activeProfile, seriesLocalKey, forgetAccountSeriesData } = await import("./profiles.ts");
const viewer = activeProfile();
const read = () => episodeChoices(viewer);
const video = (episode, season = 1) => ({ season, episode, id: "tt17:" + season + ":" + episode });
const all = [video(1), video(2), video(3)];
const series = (videos = all, id = "tt17") => read().series(id, videos, new WeakSet(), new Set());

test("only the same admitted episode and exact series keep a label, no inferred type or mixed entry", () => {
  assert.equal(series().mark({ ...all[0] }, "recap"), false);
  assert.equal(series().mark(all[0], "mixed"), false);
  assert.equal(series().mark(all[1], "recap"), true);
  assert.equal(series().kind(all[1]), "recap");
  assert.equal(series(all, "tt18").kind(all[1]), undefined);
  const rekeyed = { ...all[1], id: "another-cut" };
  const moved = { ...all[1], episode: 4 };
  assert.equal(series([rekeyed]).kind(rekeyed), undefined);
  assert.equal(series([moved]).kind(moved), undefined);
  assert.equal(series().mark(all[1], "filler"), true);
  assert.equal(series().kind(all[1]), "filler");
  assert.equal(series().mark(all[1], "filler"), true);
  assert.equal(series().kind(all[1]), undefined);
  const special = video(1, 0);
  assert.equal(series([special]).mark(special, "recap"), false);
  assert.equal(read().series("tt17", all, new WeakSet([all[1]]), new Set()).mark(all[1], "recap"), false);
  assert.equal(read().series("tt17", all, new WeakSet(), new Set([all[1].id])).mark(all[1], "recap"), false);
  assert.equal(read().hasEdits, false);
});

test("a stale control, malformed record or read denial cannot hide an episode or overwrite a later choice", () => {
  const old = read();
  assert.equal(read().toggle("recap", "skip"), true);
  assert.equal(old.toggle("filler", "skip"), false);
  assert.equal(old.reset(), false);
  const key = [...localStorage.values.keys()].find(key => key.startsWith("vortx.web.episode-choices."));
  localStorage.setItem(key, '{"recap":{"skip":"true"},"marks":[] }');
  const corrupt = read();
  assert.equal(corrupt.invalid, true);
  assert.equal(corrupt.toggle("recap", "skip"), false);
  assert.equal(corrupt.reset(), true);
  assert.equal(read().hasEdits, false);
  try {
    localStorage.fault = (op, name) => { if (op === "get" && name === key) throw Error("unavailable"); };
    assert.equal(read(), null);
  } finally { localStorage.fault = undefined; }
});

test("account, native binding and reset generation isolate local labels and account removal leaves guests alone", () => {
  const a = session("a"), b = session("b");
  const key = (s, binding) => seriesLocalKey("episode-choices", s, "synthetic", binding);
  const own = key(a, "binding"), other = key(b, "binding"), guest = key(null, undefined);
  assert.notEqual(own, key(a, "rebound"));
  assert.notEqual(own, key(session("a", 4), "binding"));
  assert.notEqual(own, other);
  for (const k of [own, other, guest]) localStorage.setItem(k, "saved");
  forgetAccountSeriesData("A");
  assert.equal(localStorage.getItem(own), null);
  for (const k of [other, guest]) assert.equal(localStorage.getItem(k), "saved");
});

test("a very long omitted run stays iterative, checks every adjacency and never loops into specials", () => {
  const many = Array.from({ length: 32000 }, (_, i) => video(i + 1));
  const next = video(1, 2), special = video(1, 0);
  const order = [special, ...many, next];
  const omit = v => v.season === 1;
  assert.equal(episodeSequence(order, many[0], omit), next);
  assert.equal(episodeSequence(order, many[0], () => true), null);
  assert.equal(episodeSequence(order, special, omit), many[0]);
  assert.equal(episodeSequence([...order.slice(0, 9000), ...order.slice(9001)], many[0], omit), "choose");
  assert.equal(episodeSequence([...order, { ...many[9000], id: "other" }], many[0], omit), "choose");
  assert.equal(episodeSequence([...order, { ...next, id: many[2].id, episode: 2 }], many[0], omit), "choose");
  assert.equal(episodeSequence([...many, video(2, 2)], many[0], omit), "choose");
});

test("once observed, a removed policy cannot authorise an old control even if the same record returns", () => {
  assert.ok(read().toggle("filler", "hide"));
  const editor = read();
  const key = seriesLocalKey("episode-choices", null, viewer.id);
  const raw = localStorage.getItem(key);
  assert.ok(raw);
  localStorage.removeItem(key);
  assert.equal(editor.current(), false);
  localStorage.setItem(key, raw);
  assert.equal(editor.current(), false);
  assert.equal(editor.toggle("filler", "hide"), false);
  assert.ok(read().reset());
});

test("native roster updates delete only retired labels, and a blocked projection refuses every read", async () => {
  const profiles = await import("./profiles.ts");
  const store = await import("./store.ts");
  const vault = await import("./vault.ts");
  const { seedOwned, storageEvent } = await import("./auth-adoption.fixtures.mjs");
  vault.startSessionAuthority();
  const account = session("synthetic-viewer");
  seedOwned(account); storageEvent();
  const scope = "account.synthetic-viewer";
  const install = binding => {
    const row = { id: "viewer-id", name: "Synthetic", binding, look: {}, restricted: false };
    profiles.setNativeProfiles(scope, [row]);
    store.setNativeAccountProjection({ scope, profiles: [row] });
  };
  try {
    install("original");
    const key = seriesLocalKey("episode-choices", account, "viewer-id", "original");
    assert.ok(episodeChoices(activeProfile()).toggle("recap", "hide"));
    const original = episodeChoices(activeProfile());
    assert.ok(localStorage.getItem(key));
    install("replacement");
    assert.equal(localStorage.getItem(key), null);
    assert.equal(original.current(), false);
    assert.equal(episodeChoices(activeProfile()).hasEdits, false);
    store.blockNativeAccountProjection(scope);
    assert.equal(episodeChoices(activeProfile()), null);
  } finally {
    profiles.setNativeProfiles("", null);
    store.setNativeAccountProjection(null);
  }
});
