import { beforeEach, test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";
import { Storage } from "./auth-adoption.fixtures.mjs";

const local = globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
globalThis.document = { documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } } };
globalThis.window = new EventTarget();
globalThis.matchMedia = () => ({ matches: false });
globalThis.fetch = () => { throw new Error("Library fixtures never fetch"); };

const key = "vortx.web.library.v1";
const active = "vortx.web.activeProfile.v1";
const owner = { id: "owner", name: "Owner", main: true };
const overlay = { id: "overlay", name: "Overlay" };
local.values.set("vortx.web.profiles.v1", JSON.stringify([owner, overlay]));
local.values.set(active, owner.id);
const store = await import("./store.ts");
const { applySyncDoc } = await import("./account.ts");
const { renderLibrary } = await import("../views/library.ts");
const saved = { id: "tt1", type: "movie", name: "Saved", poster: "https://img.invalid/1", future: { a: 1 } };
const fresh = { id: "live:2", type: "channel", name: "New 📺" };
const damaged = [null, 9, "x", [], {}, { id: fresh.id }, { ...saved, type: " " },
  { ...saved, id: "\ud800" }, { ...saved, type: "\udc01" }, { ...saved, name: [] }, { ...saved, id: "" }];
const read = (id = key) => JSON.parse(local.values.get(id));
const libraryWrites = () => local.writes.filter(([, k]) => k.startsWith(key));

beforeEach(() => {
  store.setNativeAccountProjection(null);
  local.fault = undefined;
  local.values.set(active, owner.id);
  for (const k of local.values.keys()) if (k.startsWith(key) || k.startsWith("vortx.web.librarySort.") || k.startsWith("vortx.web.cw.")) local.values.delete(k);
  local.writes.length = 0;
});

test("the real Library renders every healthy title around malformed data without a repair write", () => {
  const raw = JSON.stringify([...damaged, saved, { ...fresh, poster: { toString: null } },
    { ...fresh, id: "live:3", poster: "\ud800" }], null, 2);
  local.values.set(key, raw);
  const host = {};
  renderLibrary(host);
  assert.match(host.innerHTML, /#\/detail\/channel\/live%3A2/);
  assert.match(host.innerHTML, /https:\/\/img.invalid\/1/);
  assert.match(host.innerHTML, /New 📺/);
  assert.deepEqual(store.libraryItems().map(item => item.id), ["tt1", "live:2", "live:3"]);
  assert.equal(store.inLibrary("tt1"), true);
  assert.equal(store.inLibrary("\ud800"), false);
  assert.equal(store.browserLibraryItems()[1].poster, undefined);
  assert.equal(store.browserLibraryItems()[2].poster, undefined);
  assert.equal(local.values.get(key), raw);
  assert.deepEqual(libraryWrites(), []);
});

test("an interactive save and both removal controls retain unrelated entries, metadata and order", () => {
  const raw = [...damaged, saved, { ...fresh, id: "other", poster: ["unusable"], unknown: true }];
  local.values.set(key, JSON.stringify(raw, null, 2));
  assert.equal(store.toggleLibrary(fresh), true);
  assert.deepEqual(read(), [fresh, ...raw]);
  assert.equal(store.toggleLibrary(fresh), false);
  assert.deepEqual(read(), raw);
  assert.equal(store.removeFromLibrary("missing"), false);
  assert.equal(store.removeFromLibrary(saved.id), true);
  assert.deepEqual(read(), raw.filter(row => row !== saved));
  assert.equal(store.toggleLibrary({ ...fresh, id: " " }), false);
  assert.equal(libraryWrites().length, 3);
});

test("manual edits target the active overlay, sync unions target the owner and explicit scopes only", () => {
  const secondary = key + ".overlay", other = key + ".other";
  local.values.set(active, overlay.id);
  for (const k of [key, secondary, other]) local.values.set(k, JSON.stringify([...damaged, saved]));
  assert.equal(store.toggleLibrary(fresh), true);
  assert.deepEqual(read(secondary), [fresh, ...damaged, saved]);
  assert.deepEqual(read(), [...damaged, saved]);
  const input = [...damaged, { ...saved, name: "Overwritten" }, fresh, { ...fresh, name: "Duplicate" }];
  assert.equal(store.mergeLibrary(input), true);
  assert.equal(store.mergeLibraryForScope("other", input), true);
  assert.equal(store.mergeLibraryForScope("", input), false);
  assert.equal(store.mergeLibraryForScope(overlay.id, input), false);
  for (const k of [key, other]) assert.deepEqual(read(k), [...damaged, saved, fresh]);
  assert.equal(store.removeFromLibrary(fresh.id), true);
  assert.deepEqual(read(secondary), [...damaged, saved]);
  assert.equal(libraryWrites().length, 4);
});

for (const bad of ["", "not JSON", "null", "{}", "false", '"text"', "unavailable"]) {
  test("an unreadable or non-array document is never treated as an empty library: " + bad, () => {
    const scoped = key + ".overlay";
    for (const k of [key, scoped]) local.values.set(k, bad);
    if (bad === "unavailable") local.fault = (op, k) => {
      if (op === "get" && k.startsWith(key)) throw new Error("blocked");
    };
    assert.deepEqual(store.browserLibraryItems(), []);
    assert.equal(store.toggleLibrary(fresh), false);
    assert.equal(store.removeFromLibrary(saved.id), false);
    assert.equal(store.mergeLibrary([fresh]), false);
    assert.equal(store.mergeLibraryForScope(overlay.id, [fresh]), false);
    assert.deepEqual(libraryWrites(), []);
    for (const k of [key, scoped]) assert.equal(local.values.get(k), bad);
  });
}

test("an absent key is writable but a quota failure neither reports a change nor hides a saved card", () => {
  assert.equal(store.toggleLibrary(saved), true);
  const raw = local.values.get(key);
  local.fault = (op, k) => { if (op === "before-set" && k.startsWith(key)) throw new Error("quota"); };
  assert.equal(store.toggleLibrary(fresh), false);
  assert.equal(store.toggleLibrary(saved), true, "still saved");
  assert.equal(store.inLibrary(saved.id), true);
  assert.equal(store.removeFromLibrary(saved.id), false);
  assert.equal(store.mergeLibrary([fresh]), false);
  assert.equal(store.mergeLibraryForScope(overlay.id, [fresh]), false);
  assert.equal(local.values.get(key), raw);
  assert.equal(libraryWrites().length, 1);
});

test("the real Library remove handler leaves the card on failed writes", () => {
  const source = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const body = source.slice(source.indexOf("function wireGlobalClicks()"), source.indexOf("/** Dismiss the branded splash"));
  let click, removed = 0;
  const node = { dataset: { id: saved.id, kind: "lib" }, closest: () => ({ remove: () => removed++ }) };
  const page = { body: { addEventListener: (_, handler) => { click = handler; } }, addEventListener() {} };
  Function("document", "actionOf", "removeFromLibrary", stripTypeScriptTypes(body) + "\nwireGlobalClicks();")(
    page, () => ({ action: "remove-saved", node }), store.removeFromLibrary);
  local.values.set(key, JSON.stringify([saved]));
  local.fault = op => { if (op === "before-set") throw new Error("quota"); };
  click({ preventDefault() {} });
  assert.equal(removed, 0);
  local.fault = undefined;
  click({ preventDefault() {} });
  assert.equal(removed, 1);
  assert.deepEqual(read(), []);
});

test("blocked, absent, pending, PIN and Kids native profiles never write a browser save", () => {
  for (const flag of ["blocked", "missing", "pending", "locked", "kids"]) {
    const profile = { id: owner.id, binding: "binding", [flag]: true };
    store.setNativeAccountProjection({ scope: "A", profiles: flag === "missing" ? [] : [profile] });
    if (flag === "blocked") store.blockNativeAccountProjection("A");
    assert.deepEqual(store.browserLibraryItems(), []);
    assert.equal(store.toggleLibrary(fresh), false);
    assert.equal(store.removeFromLibrary(saved.id), false);
  }
  assert.deepEqual(libraryWrites(), []);
  store.setNativeAccountProjection({ scope: "A", profiles: [{ id: owner.id, binding: "first" }] });
  assert.equal(store.toggleLibrary(fresh), true);
  assert.deepEqual(read(key + ".A.owner.first"), [fresh]);
  store.setNativeAccountProjection({ scope: "A", profiles: [{ id: owner.id, binding: "replacement" }] });
  assert.equal(store.removeFromLibrary(fresh.id), false);
  assert.deepEqual(read(key + ".A.owner.first"), [fresh]);
});

test("legacy hydration isolates invalid routes and timing while keeping each valid progress clock", () => {
  const bad = { toString: null };
  const watch = { ...fresh, v: "channel:2:3", t: "12.5", d: "100", lastWatched: 123 };
  const batch = [
    { ...saved, t: bad, d: 200 }, { ...saved, id: "bad-duration", t: 7, d: bad },
    { ...saved, id: "infinite", t: 7, d: "Infinity" }, { ...saved, id: "array", t: [7], d: 30 },
    { ...saved, id: "boolean", t: true, d: 10 }, { ...saved, id: "\ud800", t: 7, d: 20 },
    { ...saved, id: "bad-type", type: "\ud800", t: 7, d: 20 },
    { ...saved, id: "bad-resume", v: "\ud800", t: 7, d: 20 }, watch,
  ];
  assert.equal(applySyncDoc({ vortx: { library: batch, byProfile: {
    overlay: { library: [...batch.slice(0, -1), { ...watch, id: "overlay-valid", v: "overlay:1", t: 20 }] },
  } } }), true);
  assert.equal(store.inLibrary(saved.id), true, "invalid progress does not hide a valid title");
  assert.equal(store.inLibrary("\ud800"), false);
  assert.deepEqual(store.continueWatching().map(row => [row.resumeId, row.position, row.updatedAt]), [["channel:2:3", 12.5, 123000]]);
  local.values.set(active, overlay.id);
  assert.deepEqual(store.continueWatching().map(row => [row.resumeId, row.position]), [["overlay:1", 20]]);
  assert.equal(store.inLibrary("overlay-valid"), true);
  assert.equal(store.inLibrary(fresh.id), false);
});

test("escaped but lossless poster links and names stay editable in both directions", () => {
  local.values.set(key, '[{"id":"tt1", "type":"movie", "name":"Caf\\u00e9", "poster":"https:\\/\\/img.invalid\\/x"}]');
  assert.equal(store.mergeLibrary([fresh]), true);
  assert.equal(store.toggleLibrary(fresh), false);
  assert.deepEqual(read(), [{ id: "tt1", type: "movie", name: "Café", poster: "https://img.invalid/x" }]);
});

test("the received native Library hides unrouteable identities without changing the projection", async () => {
  const { projectNativeSync } = await import("./nativeSyncProjection.ts");
  const { setNativeProfiles } = await import("./profiles.ts");
  const sample = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const id = sample.nativeSync.ownerProfileId;
  const bucket = sample.nativeSync.libraries[id];
  const invalid = structuredClone(Object.values(bucket.records)[0]);
  invalid.value.id = "\ud800";
  const identity = invalid.value.type + ":" + invalid.value.id;
  bucket.records[identity] = invalid;
  bucket.order.ids.push(identity);
  const view = projectNativeSync(sample);
  const original = structuredClone(view.libraryByProfile[id]);
  assert.ok(original.some(row => row.id === invalid.value.id));
  try {
    setNativeProfiles(view.scope, view.profiles.map(profile => ({ ...profile, restricted: false, look: {} })));
    store.setNativeAccountProjection(view);
    const host = {};
    renderLibrary(host);
    assert.match(host.innerHTML, /tt-saved/);
    assert.ok(!store.nativeLibraryItems().some(row => row.id === invalid.value.id));
    assert.deepEqual(view.libraryByProfile[id], original);
    assert.deepEqual(libraryWrites(), []);
  } finally {
    store.setNativeAccountProjection(null);
    setNativeProfiles("", null);
  }
});

test("an edit must not round away a future field's exact numeric value", () => {
  const raw = '[{"id":"tt1","name":"Saved","type":"movie"},{"future":9007199254740993}]';
  local.values.set(key, raw);
  store.mergeLibrary([fresh]);
  store.removeFromLibrary(saved.id);
  assert.match(local.values.get(key), /9007199254740993/);
});

const titles = [
  { ...saved, id: "tt8", name: "Zulu" },
  { ...saved, id: "tt4", name: "Alpha" },
  { ...saved, id: "tt2", name: "alpha" },
  { ...saved, id: "tt1", name: "Beta", type: "series" },
];

function libraryPage() {
  const { document } = createFakeDom();
  const host = document.createElement("main");
  document.body.appendChild(host);
  renderLibrary(host);
  const section = (id) => host.querySelector('[aria-labelledby="' + id + '"]');
  const picker = (id = "rail-library") => {
    const select = section(id).querySelector("select");
    assert.ok(select, "Missing sort for " + id);
    assert.equal(select.getAttribute("aria-label"), "Sort " + section(id).querySelector("h2").textContent);
    return select;
  };
  const ids = (id = "rail-library") => section(id).querySelectorAll("a").map(a => a.getAttribute("href").split("/").at(-1));
  return { document, host, section, picker, ids };
}

function choose(select, value) {
  assert.ok(select.querySelector('option[value="' + value + '"]'));
  select.value = value;
  select.dispatchEvent(new FakeEvent("change", { bubbles: true }));
}

test("Library sorts both ways with stable ties, keeps focus and never restores a removed card", () => {
  const raw = JSON.stringify([null, ...titles], null, 2);
  local.values.set(key, raw);
  const { document, host, picker, ids } = libraryPage();
  const select = picker();
  const lists = host.querySelector("#mdblist-lists");
  select.focus();
  assert.deepEqual(ids(), ["tt8", "tt4", "tt2", "tt1"]);
  choose(select, "az");
  assert.deepEqual(ids(), ["tt4", "tt2", "tt1", "tt8"]);
  choose(select, "za");
  assert.deepEqual(ids(), ["tt8", "tt1", "tt4", "tt2"]);
  assert.equal(picker(), select);
  assert.equal(document.activeElement, select);
  assert.equal(host.querySelector("#mdblist-lists"), lists);
  assert.equal(local.values.get(key), raw);
  assert.deepEqual(libraryWrites(), []);
  assert.equal(store.removeFromLibrary("tt4"), true);
  host.querySelector('[data-id="tt4"]').closest(".card-wrap").remove();
  choose(select, "default");
  assert.deepEqual(ids(), ["tt8", "tt2", "tt1"]);
});

test("progress ordering respects episode aliases, type, equal and missing dates, and unknown state", () => {
  const progress = { ...saved, resumeId: "tt1", position: 10, duration: 120, updatedAt: 50 };
  const history = JSON.stringify([
    { ...progress, type: "series", id: "tmdb:20", resumeId: "tt1:2:3", updatedAt: 100 },
    { ...progress, type: "series", id: "tt8", resumeId: "tt8:1:1", updatedAt: 200 },
    { ...progress, id: "tt2", resumeId: "tt2" },
    { ...progress, id: "tt4", resumeId: "tt4" },
    { ...progress, id: "tt3", resumeId: "tt3", updatedAt: undefined },
    { ...progress, id: "tt7", resumeId: "tt7", position: 0, updatedAt: 300 },
  ]);
  local.values.set("vortx.web.cw.v1", history);
  local.values.set(key, JSON.stringify([{ ...saved, id: "tt7" }, { ...saved, id: "tt3" }, ...titles]));
  const { picker, ids } = libraryPage();
  choose(picker(), "progress");
  assert.deepEqual(ids(), ["tt1", "tt4", "tt2", "tt3", "tt7", "tt8"]);
  assert.equal(local.values.get("vortx.web.cw.v1"), history);
});

test("local sort survives returns per profile, rejects stale changes and tolerates unavailable storage", () => {
  for (const k of [key, key + ".overlay"]) local.values.set(k, JSON.stringify(titles));
  const { host, picker, ids } = libraryPage();
  const stale = picker();
  choose(stale, "az");
  local.values.set(active, overlay.id);
  choose(stale, "za");
  assert.equal(local.writes.length, 1);
  renderLibrary(host);
  assert.deepEqual(ids(), ["tt8", "tt4", "tt2", "tt1"]);
  choose(picker(), "za");
  local.values.set(active, owner.id);
  renderLibrary(host);
  choose(stale, "default");
  assert.deepEqual(ids(), ["tt4", "tt2", "tt1", "tt8"]);
  assert.equal(picker().querySelector("option[selected]").getAttribute("value"), "az");
  local.values.set(active, overlay.id);
  renderLibrary(host);
  assert.deepEqual(ids(), ["tt8", "tt1", "tt4", "tt2"]);
  assert.equal(local.writes.length, 2);
  const preference = local.writes[1][1];
  local.values.set(preference, '"><img src=x>');
  renderLibrary(host);
  assert.deepEqual(ids(), ["tt8", "tt4", "tt2", "tt1"]);
  assert.doesNotMatch(host.innerHTML, /src=x/);
  local.fault = (_, k) => { if (k === preference) throw new Error("blocked"); };
  renderLibrary(host);
  choose(picker(), "az");
  assert.deepEqual(ids(), ["tt4", "tt2", "tt1", "tt8"]);
  assert.equal(local.writes.length, 2);
});

test("Account Watchlist, Account Library and browser saves keep independent device orders per binding", () => {
  const view = { scope: "account", profiles: [{ ...owner, binding: "first" }],
    libraryByProfile: { owner: titles }, watchlistByProfile: { owner: titles.map((row, i) => ({ ...row, addedAt: i || undefined })) },
    continueByProfile: {}, watchRemovalsByProfile: {} };
  const original = structuredClone(view);
  store.setNativeAccountProjection(view);
  const browserKey = store.profileLocalKey(key);
  const raw = JSON.stringify(titles);
  local.values.set(browserKey, raw);
  const { host, section, picker, ids } = libraryPage();
  const watch = "rail-watchlist", browser = "rail-browser-saved";
  assert.deepEqual(ids(watch), ["tt1", "tt2", "tt4", "tt8"]);
  const otherCard = section(watch).querySelector("a");
  choose(picker(), "az");
  assert.equal(section(watch).querySelector("a"), otherCard);
  choose(picker(watch), "za");
  renderLibrary(host);
  assert.deepEqual(ids(), ["tt4", "tt2", "tt1", "tt8"]);
  assert.deepEqual(ids(watch), ["tt8", "tt1", "tt2", "tt4"]);
  assert.deepEqual(ids(browser), ["tt8", "tt4", "tt2", "tt1"]);
  assert.equal(section("rail-library").querySelector("button"), null);
  assert.ok(section(watch).querySelector('button[data-kind="watchlist"]'));
  assert.ok(section(browser).querySelector('button[data-kind="lib"]'));
  choose(picker(browser), "az");
  renderLibrary(host);
  assert.deepEqual(ids(browser), ["tt4", "tt2", "tt1", "tt8"]);
  assert.equal(local.values.get(browserKey), raw);
  assert.deepEqual(view, original);
  assert.ok(local.writes.every(([, k]) => k.startsWith("vortx.web.librarySort.")));
  store.setNativeAccountProjection({ ...view, profiles: [{ ...owner, binding: "second" }] });
  renderLibrary(host);
  assert.deepEqual(ids(), ["tt8", "tt4", "tt2", "tt1"]);
  assert.deepEqual(ids(watch), ["tt1", "tt2", "tt4", "tt8"]);
  store.blockNativeAccountProjection(view.scope);
  renderLibrary(host);
  assert.equal(host.querySelector("select"), null);
});
