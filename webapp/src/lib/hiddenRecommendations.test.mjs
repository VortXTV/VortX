import assert from "node:assert/strict";
import test from "node:test";
import { registerHooks } from "node:module";
import { readFileSync } from "node:fs";
import { fresh, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

// Exercise the mounted views. There is no playback, remote account or live provider in this fixture.
const services = {
  "../lib/player": "export const play=async()=>{}, currentPlayToken=()=>1, setSkipSegments=()=>{}, close=()=>{}, isPlayerOpen=()=>false;",
  "../lib/trailer": "export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>'en';",
  "../lib/skip": "export const fetchSkipSegments=async()=>[];",
  "../lib/account": "export const currentSession=()=>null, accountSyncStatus=()=>({}), signOut=()=>{}, retryAccountSync=()=>{};",
  "../lib/controllerInput": "export const connectedControllerFamily=()=>null;",
};
registerHooks({ resolve(specifier, context, next) {
  if (services[specifier] && /views\/(detail|settings)\.ts/.test(context.parentURL)) {
    return { url: "data:text/javascript," + encodeURIComponent(services[specifier]), shortCircuit: true };
  }
  return next(specifier, context);
} });

const profilesKey = "vortx.web.profiles.v1", selected = "vortx.web.activeProfile.v1";
const people = [{ id: "one", name: "Owner", avatar: "O", look: {} }, { id: "two", name: "Other", avatar: "T", look: {} }];
const item = (id, name = "A title", type = "movie") => ({ id, name, type });
const first = item("opaque:Part:01", "My <film>");
const second = item("opaque:part:01", "Other film");
const flush = () => new Promise(resolve => setImmediate(resolve));
const storage = key => window.dispatchEvent(Object.assign(new Event("storage"), { key }));

async function fixture(account, values) {
  const f = await fresh();
  globalThis.HTMLElement = globalThis.HTMLButtonElement = class {};
  const dom = createFakeDom({ Base: HTMLElement });
  globalThis.document = dom.document;
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  dom.FakeElement.prototype.append = function(...nodes) { for (const n of nodes) this.appendChild(n); };
  dom.FakeElement.prototype.replaceChildren = function(...nodes) { this.textContent = ""; this.append(...nodes); };
  const click = dom.FakeElement.prototype.click;
  dom.FakeElement.prototype.click = function() { this.onclick?.(new FakeEvent("click")); click.call(this); };
  globalThis.location.hash = "#/";
  Object.assign(window, { setInterval: () => 1, clearInterval() {} });
  if (values) f.local.values = new Map(values);
  f.local.values.set(profilesKey, JSON.stringify(people));
  f.local.values.set(selected, "one");
  if (account) seedOwned(account);
  f.vault.startSessionAuthority();
  const store = await import("./store.ts" + f.query);
  const profiles = await import("./profiles.ts" + f.query);
  const host = document.body.appendChild(document.createElement("main"));
  const find = selector => host.querySelector(selector);
  const all = selector => host.querySelectorAll(selector);
  const provider = { transportUrl: "https://provider.invalid/private/manifest.json", manifest: {
    id: "provider", resources: ["meta", "catalog"], types: ["movie"],
    catalogs: [{ type: "movie", id: "row", name: "Ordinary", extraSupported: ["genre"] }],
  } };
  f.local.values.set("vortx.web.addons.v1", JSON.stringify([provider.transportUrl]));
  const calls = [];
  globalThis.fetch = async (url) => {
    calls.push(url);
    return Response.json(url.includes("/meta/") ? { meta: { ...item("source", "Seed"), genres: ["Drama"] } } :
      { metas: [first, second] });
  };
  return { ...f, store, profiles, host, find, all, calls, provider };
}

test("Not interested on Top Picks leaves the catalogue alone, supports one-step Undo and applies on Detail", async () => {
  const f = await fixture();
  const board = await import("../views/board.ts" + f.query);
  const detail = await import("../views/detail.ts" + f.query);
  f.store.toggleLibrary(item("source", "Seed"));
  const providers = [f.provider];
  await board.loadBoard(providers, board.renderBoardShell(f.host, providers));
  f.find("#home-taste").click();
  await flush();
  const picks = () => f.all("#top-picks-body .poster").map(p => p.getAttribute("title"));
  assert.deepEqual(picks(), [first.name, second.name]);
  const calls = f.calls.length;
  assert.equal(f.find("[data-dismiss-pick]").textContent, "Not interested");
  const repeat = keydown("Enter", { repeat: true });
  f.find("[data-dismiss-pick]").dispatchEvent(repeat);
  assert.equal(repeat.defaultPrevented, true, "a held key cannot hide the following card");
  f.find("[data-dismiss-pick]").click();
  assert.deepEqual(picks(), [second.name]);
  assert.equal(f.all("#rail-body-0 .poster").length, 2);
  assert.equal(f.find("#rail-body-0 [data-dismiss-pick]"), null);
  f.find("[data-dismiss-pick]").click();
  assert.match(f.find("#home-restore-picks").textContent, /Undo/);
  f.find("#home-restore-picks").click();
  assert.deepEqual(picks(), [second.name]);
  assert.equal(f.calls.length, calls);
  board.disposeFeatured();
  location.hash = "#/detail/movie/source";
  await detail.openDetail(f.host, providers, "movie", "source", null);
  await flush();
  const titles = () => f.all(".detail-rail .poster").map(p => p.getAttribute("title"));
  assert.deepEqual(titles(), [second.name]);
  const before = f.calls.length;
  f.find(".detail-rail [data-dismiss-pick]").click();
  assert.deepEqual(titles(), []);
  assert.equal(document.activeElement, f.find("[data-undo-pick]"));
  f.find("[data-undo-pick]").click();
  assert.deepEqual(titles(), [second.name]);
  assert.equal(f.calls.length, before);
  const editor = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations();
  const saved = f.local.getItem(editor.key);
  const previouslyMounted = f.find("[data-dismiss-pick]");
  f.local.values.delete(editor.key);
  storage(editor.key);
  assert.deepEqual(titles(), [first.name, second.name]);
  previouslyMounted.click();
  assert.equal(f.local.getItem(editor.key), null);
  f.local.values.set(editor.key, saved);
  storage(editor.key);
  assert.deepEqual(titles(), [second.name]);
  f.local.values.set(selected, "two");
  storage(selected);
  assert.equal(f.find("#rail-more"), null);
  assert.equal(f.calls.length, before);
  f.local.values.set(selected, "one");
  assert.equal(f.store.libraryItems()[0].name, "Seed");
  detail.closeDetail();
});

test("settings restores only one typed title, never indexes private names, and retires on viewer change", async () => {
  const f = await fixture();
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const picks = hiddenRecommendations();
  assert.ok(picks.read().hide({ ...first, releaseInfo: "1999" }));
  assert.ok(picks.read().hide({ ...first, type: "series" }));
  const { renderSettings, disposeSettingsHistory } = await import("../views/settings.ts" + f.query);
  renderSettings(f.host);
  assert.doesNotMatch(f.host.textContent, /My <film>/);
  const search = f.find("#settings-search");
  search.value = "not interested";
  search.dispatchEvent(new FakeEvent("input"));
  const manage = f.find("[data-manage-picks]");
  assert.equal(manage.closest("section").hidden, false);
  manage.click();
  assert.match(f.host.textContent, /My <film> \(1999\)/);
  search.value = "My <film>";
  search.dispatchEvent(new FakeEvent("input"));
  assert.equal(manage.closest("section").hidden, true);
  search.value = "restore recommendations";
  search.dispatchEvent(new FakeEvent("input"));
  assert.equal(manage.closest("section").hidden, false);
  assert.equal(f.find("film"), null);
  const restores = () => f.all("[data-restore-pick]");
  assert.equal(restores().length, 2);
  assert.match(restores()[0].getAttribute("aria-label"), /Series/);
  restores()[0].click();
  assert.equal(restores().length, 1);
  assert.equal(document.activeElement, restores()[0]);
  assert.equal(picks.read().has(first), true);
  assert.equal(picks.read().has({ ...first, type: "series" }), false);
  const stale = restores()[0];
  const writes = f.local.writes.length;
  f.local.values.set(selected, "two");
  storage(selected);
  assert.doesNotMatch(f.host.textContent, /My <film>/);
  stale.click();
  assert.equal(f.local.writes.length, writes);
  disposeSettingsHistory();
  assert.equal(f.calls.length, 0);
});

test("the player remote hides and undoes without opening a title or changing the current film guide", async () => {
  const f = await fixture();
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const { mountPlayerBrowser } = await import("./playerBrowseView.ts" + f.query);
  f.host.innerHTML = '<button id="pl-browse"></button>';
  const model = { item: item("tt0371746", "Film"), current: () => true, metadataKey: () => "", episodes: () => [],
    related: async () => [first, second], open: () => assert.fail("unexpected open"), recommendations: hiddenRecommendations() };
  for (let i = 0; i < 100; i++) assert.ok(model.recommendations.read().hide(item("full-" + i)));
  const full = f.local.getItem(model.recommendations.key);
  const drawer = mountPlayerBrowser(f.host, model, { allowed: () => true, seconds: () => 10, show() {} });
  drawer.open("titles", true);
  await flush();
  const guide = f.find(".pb-rail");
  assert.ok(guide && !guide.querySelector("[data-dismiss-pick]"));
  const more = f.all(".pb-rail")[1];
  const choose = () => drawer.gamepad({ action: "select", repeat: false });
  assert.equal(more.querySelector("[data-dismiss-pick]"), null, "action appears only on demand");
  more.querySelector(".pb-card").focus();
  drawer.gamepad({ action: "moveDown" });
  assert.equal(document.activeElement, f.find("[data-dismiss-pick]"));
  choose();
  assert.equal(model.recommendations.read().has(first), true);
  assert.equal(document.activeElement, f.find("[data-undo-pick]"));
  choose();
  assert.equal(model.recommendations.read().has(first), false);
  assert.equal(f.local.getItem(model.recommendations.key) === full, true, "Undo restores even the oldest entry at capacity");
  assert.equal(f.find(".pb-rail"), guide);
  assert.equal(f.calls.length, 0);
  more.querySelectorAll(".pb-card")[1].focus();
  drawer.gamepad({ action: "moveDown" });
  assert.equal(document.activeElement, f.find("[data-dismiss-pick]"));
  assert.match(document.activeElement.getAttribute("aria-label"), /Other film/);
  const stale = document.activeElement;
  f.local.values.set(selected, "two");
  storage(selected);
  stale.click();
  assert.equal(more.querySelector(".pb-card"), null);
  assert.doesNotMatch(more.textContent, /My <film>|Other film/);
  drawer.dispose();
});

test("case-sensitive opaque keys, bounded local records, stale writes, quota and no raw addresses", async () => {
  const f = await fixture();
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const viewer = hiddenRecommendations();
  const stale = viewer.read();
  assert.ok(viewer.read().hide({ ...first, poster: "https://art.invalid/private", description: "private" }));
  assert.equal(viewer.read().has(second), false);
  assert.doesNotMatch(f.store.exportBackup(), /My <film>|opaque:Part:01|home\.hidden/);
  assert.equal(viewer.read().has({ ...first, type: "series" }), false);
  assert.equal(stale.hide(second), false);
  assert.equal(viewer.read().hide(item("https://secret.invalid/a?token=key", "https://secret.invalid/a?token=key")), true);
  assert.ok(viewer.read().hide(item("opaque:private", " opaque:private ")));
  assert.equal(viewer.read().entries[0].label, "Untitled movie");
  assert.doesNotMatch(f.local.getItem(viewer.key), /opaque:|private|invalid|token=|secret/);
  f.local.fault = op => { if (op === "before-set") throw Error("quota"); };
  assert.equal(viewer.read().hide(second), false);
  assert.equal(viewer.read().has(second), false);
  f.local.fault = undefined;
  for (let i = 0; i < 100; i++) assert.equal(viewer.read().hide(item("title-" + i)), true);
  assert.equal(viewer.read().entries.length, 100);
  assert.equal(viewer.read().has(first), false);
  f.local.values.set(viewer.key, "{future}");
  assert.equal(viewer.read(), null);
  assert.equal(f.local.getItem(viewer.key), "{future}");
});

test("a reset with the same account ID, a reused slot, Kids and an unconfirmed viewer never inherit private labels", async () => {
  const f = await fixture(session());
  const open = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations;
  assert.ok(open().read().hide(first));
  const reload = await fixture(session(), f.local.values);
  assert.equal((await import("./hiddenRecommendations.ts" + reload.query)).hiddenRecommendations().read().has(first), true);
  const reset = await fixture(session("synthetic-a", 9), f.local.values);
  const after = (await import("./hiddenRecommendations.ts" + reset.query)).hiddenRecommendations;
  assert.deepEqual(after().read().entries, []);
  reset.local.values.set(selected, "two");
  const old = after();
  assert.ok(old.read().hide(second));
  reset.profiles.deleteProfile("two");
  reset.profiles.mergeSyncedProfiles(people);
  reset.local.values.set(selected, "two");
  assert.deepEqual(after().read().entries, []);
  for (const row of [{ kids: true }, { restricted: true }]) {
    reset.local.values.set(profilesKey, JSON.stringify([people[0], { ...people[1], ...row }]));
    assert.equal(after(), null);
  }
  reset.local.values.set(selected, "missing");
  assert.equal(after(), null);
});

test("native edits require the original binding and a confirmed unrestricted projection", async () => {
  const f = await fixture(session());
  const open = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations;
  const scope = "account." + session().account.id;
  const bind = (binding, flags) => {
    const profile = { ...people[0], binding, restricted: false, ...flags };
    f.profiles.setNativeProfiles(scope, [profile]);
    f.store.setNativeAccountProjection({ scope, profiles: [profile] });
  };
  bind("first");
  const picks = open();
  assert.ok(picks.read().hide(first));
  bind("second");
  assert.deepEqual(open().read().entries, []);
  assert.equal(picks.read(), null);
  for (const restricted of ["kids", "pending", "locked", "restricted"]) {
    bind("second", { [restricted]: true });
    assert.equal(open(), null);
  }
});

test("a renamed synced viewer keeps choices, but a different main viewer sharing the local owner slot cannot inherit them", async () => {
  const f = await fixture(session());
  const open = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations;
  const bind = (id, name) => f.profiles.mergeSyncedProfiles([{ id, name, main: true }]);
  bind("main-a", "Before rename");
  const former = open();
  assert.ok(former.read().hide(first));
  bind("main-a", "After rename");
  assert.ok(open().read().has(first));
  bind("main-b", "After rename");
  assert.equal(f.profiles.activeProfileId(), "one");
  assert.deepEqual(open().read().entries, []);
  assert.equal(former.read(), null);
  bind("main-a", "Before rename");
  assert.equal(former.read(), null, "an old control cannot revive after an observed replacement");
});

const nativeScope = "account." + session().account.id;
function admit(f, rows) {
  f.store.setNativeAccountProjection({ scope: nativeScope, profiles: rows });
  f.profiles.setNativeProfiles(nativeScope, rows.map(row => ({ ...row, look: {}, restricted: !!(row.locked || row.pending || row.kids) })));
  f.local.values.set(selected + "." + nativeScope, rows.at(-1).id);
  window.dispatchEvent(new Event("vortx:profile-changed"));
}
const binding = (kind, value) => JSON.stringify({ account: { kind, value }, revision: 0, transactionId: null });
const owner = { ...people[0], main: true, binding: binding("own", "original") };
const secondary = { ...people[1], main: false, binding: binding("local_only") };

test("accepted native deletions retire the old exact slot across reload and re-import", async () => {
  const f = await fixture(session());
  const open = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations;
  admit(f, [owner, secondary]);
  const editor = open();
  assert.ok(editor.read().hide(first));
  const reload = await fixture(session(), f.local.values);
  const reopen = (await import("./hiddenRecommendations.ts" + reload.query)).hiddenRecommendations;
  admit(reload, [owner, secondary]);
  assert.ok(reopen().read().has(first));
  admit(reload, [owner]);
  assert.equal(reload.local.getItem(editor.key) === null, true, "the deleted viewer's local titles must be removed");
  admit(reload, [owner, { ...secondary, name: "Replacement" }]);
  assert.deepEqual(reopen().read().entries, []);
});

test("a shared viewer requires a live unrestricted parent and retires on parent rebind", async () => {
  const f = await fixture(session());
  const open = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations;
  const child = { ...secondary, binding: binding("shared", owner.id) };
  admit(f, [owner, child]);
  const editor = open();
  assert.ok(editor.read().hide(first));
  admit(f, [{ ...owner, binding: binding("own", "next") }, child]);
  assert.deepEqual(open().read().entries, []);
  assert.equal(editor.read(), null);
  admit(f, [owner, child]);
  assert.deepEqual(open().read().entries, []);
  admit(f, [{ ...owner, kids: true }, child]);
  assert.equal(open(), null);
  admit(f, [child]);
  assert.equal(open(), null);
});

test("native maturity ceilings suppress private labels without changing the serialized projection", async () => {
  const f = await fixture(session());
  const open = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations;
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + f.query);
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const profile = doc.nativeSync.profiles[doc.nativeSync.ownerProfileId].profile;
  const before = projectNativeSync(doc);
  admit(f, before.profiles.filter(row => row.main));
  assert.ok(open()?.read()?.hide(first));
  profile.parental = { ...profile.parental, maturityCeiling: 12 };
  const after = projectNativeSync(doc);
  assert.equal(JSON.stringify(before) === JSON.stringify(after), true);
  admit(f, after.profiles.filter(row => row.main));
  assert.equal(open() == null, true);
});

test("a failed native purge cannot re-expose labels after reimport, and the next clean pass recovers", async () => {
  const f = await fixture(session());
  const open = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations;
  admit(f, [owner, secondary]);
  const editor = open();
  assert.ok(editor.read().hide(first));
  f.local.fault = (op, key) => {
    if (key === editor.key && ["before-remove", "before-set"].includes(op)) throw Error("cleanup blocked");
  };
  admit(f, [owner]);
  admit(f, [owner, secondary]);
  assert.equal(open()?.read()?.entries.length ?? 0, 0);
  f.local.fault = undefined;
  admit(f, [owner, secondary]);
  assert.deepEqual(open().read().entries, []);
});

async function player(f, overrides = {}) {
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const { mountPlayerBrowser } = await import("./playerBrowseView.ts" + f.query);
  f.host.innerHTML = '<button id="pl-browse"></button>';
  const model = { item: item("movie"), current: () => true, metadataKey: () => "", episodes: () => [],
    related: async () => [first, second], open: () => assert.fail("unexpected open"),
    recommendations: hiddenRecommendations(), ...overrides };
  const drawer = mountPlayerBrowser(f.host, model, { allowed: () => true, seconds: () => 10, show() {} });
  drawer.open("titles", true);
  await flush();
  return drawer;
}

test("player recommendation context opens by keyboard, click or deliberate hold, cancels on drag and never opens the title", async t => {
  const f = await fixture();
  const drawer = await player(f);
  const card = f.find(".pb-card");
  const action = () => f.find("[data-dismiss-pick]");
  assert.equal(action(), null);
  assert.equal(drawer.key(keydown("F10", { shiftKey: true })), true);
  assert.equal(document.activeElement, action());
  drawer.key(keydown("Escape"));
  assert.equal(document.activeElement, card);
  assert.equal(action(), null);
  f.find(".pb-options").click();
  assert.equal(document.activeElement, action());
  drawer.dismiss();
  assert.equal(action(), null);
  const right = new FakeEvent("contextmenu", { bubbles: true });
  card.dispatchEvent(right);
  assert.equal(right.defaultPrevented, true);
  assert.equal(document.activeElement, action());
  drawer.gamepad({ action: "back" });
  let pending;
  t.mock.method(window, "setTimeout", fn => { pending = fn; return 1; });
  t.mock.method(window, "clearTimeout", () => { pending = undefined; });
  const pointer = (type, clientX = 12) => card.dispatchEvent(new FakeEvent(type,
    { bubbles: true, pointerType: "touch", pointerId: 4, button: 0, clientX, clientY: 4 }));
  pointer("pointerdown");
  pointer("pointermove", 24);
  assert.equal(pending, undefined);
  pointer("pointerdown");
  f.all(".pb-card")[1].dispatchEvent(new FakeEvent("blur"));
  pointer("pointermove", 13);
  pending();
  pointer("pointerup");
  action().blur();
  const retargeted = new FakeEvent("click", { bubbles: true, detail: 1 });
  f.find(".pb-context").dispatchEvent(retargeted);
  assert.ok(retargeted.defaultPrevented, "the release cannot click through onto the menu");
  assert.equal(document.activeElement, action(), "the menu keeps its focus after release");
  card.click();
  assert.ok(action() && drawer.panel(), "compatibility click after a hold does not choose or dismiss");
  drawer.key(keydown("Escape"));
  pointer("pointerdown");
  drawer.dispose();
  assert.equal(pending, undefined);
  assert.equal(f.calls.length, 0);
});

test("player motion keeps navigation smooth, exit inert, and reduced motion and ownership retirement immediate", async () => {
  const f = await fixture(), animations = [], moves = [];
  const prototype = Object.getPrototypeOf(f.host);
  prototype.animate = function(frames) {
    const effect = { frames, finished: new Promise(resolve => { this.finishAnimation = resolve; }), cancel() {} };
    animations.push(effect);
    return effect;
  };
  prototype.scrollIntoView = options => moves.push(options);
  const drawer = await player(f);
  assert.ok(animations.some(({frames}) => frames.some(frame => frame.opacity === 0 && frame.transform)));
  drawer.gamepad({ action: "moveRight" });
  assert.equal(moves.at(-1).behavior, "smooth");
  const panel = drawer.panel(), before = animations.length;
  drawer.dismiss();
  assert.ok(animations.length > before);
  assert.equal(panel.inert, true);
  assert.equal(drawer.panel(), null);
  assert.equal(document.activeElement, f.find("#pl-browse"));
  drawer.open("titles", true);
  assert.equal(panel.isConnected, false);
  await flush();
  const count = animations.length;
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(f.find(".pb-overlay"), null);
  drawer.dispose();
  document.documentElement.setAttribute("data-perf", "reduced");
  const reduced = await player(f);
  reduced.gamepad({ action: "moveRight" });
  assert.equal(moves.at(-1).behavior, "instant");
  reduced.dismiss();
  assert.equal(f.find(".pb-overlay"), null);
  assert.equal(animations.length, count);
  reduced.dispose();
});

test("player poster orientation follows the selected profile and never reveals an unwatched season still", async () => {
  const f = await fixture();
  const { renderSettings, handleSettingsClick, disposeSettingsHistory } = await import("../views/settings.ts" + f.query);
  renderSettings(f.host);
  const wide = f.find('[data-posters="landscape"]');
  assert.ok(wide);
  handleSettingsClick(wide);
  assert.equal(f.find('[data-posters="landscape"]').getAttribute("aria-pressed"), "true");
  disposeSettingsHistory();
  const poster = "https://art.invalid/poster", background = "https://art.invalid/wide";
  const episodes = [{ id: "a", season: 1, episode: 1 }, { id: "b", season: 2, episode: 1, thumbnail: "https://art.invalid/spoiler" }];
  const model = { item: { ...item("s", "Film", "series"), poster, background }, episodes: () => episodes, episode: episodes[0],
    watched: () => new Set(), related: async () => [{ ...first, type: "series", poster, background }] };
  const drawer = await player(f, model);
  const next = f.all(".pb-episode")[1];
  assert.equal(document.activeElement, next);
  assert.ok(next.querySelector(".pb-concealed"));
  assert.ok(f.find(".pb-landscape"));
  const season = f.all(".pb-rail")[1].querySelectorAll(".pb-card")[1];
  const related = f.find(".pb-pick .pb-image");
  assert.equal(season.querySelector("img").src, background);
  assert.equal(related.src, background);
  related.dispatchEvent(new FakeEvent("error"));
  assert.equal(f.find(".pb-pick .pb-image").src, poster);
  assert.ok(f.find(".pb-pick .pb-fit"));
  season.onclick({ detail: 0 });
  assert.equal(document.activeElement, next, "a jump within a page reuses the episode buttons");
  assert.ok(f.all("img").every(img => !img.src.includes("spoiler")));
  next.onclick();
  assert.ok(next.querySelector("img"), "an explicit reveal works");
  f.all(".pb-rail")[1].querySelector(".pb-card").onclick({ detail: 1 });
  assert.ok(next.querySelector(".pb-concealed"), "a touch jump dismisses the previous reveal without requiring a blur");
  drawer.dispose();
  f.profiles.setActiveProfile("two");
  const other = await player(f, model);
  assert.equal(f.find(".pb-landscape"), null);
  assert.equal(f.find(".pb-pick .pb-image").src, poster);
  other.dispose();
  assert.equal(f.calls.length, 0);
});

test("native poster preference is read only, scoped and falls back when reset", async () => {
  const f = await fixture(session());
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + f.query);
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const before = JSON.stringify(projectNativeSync(doc));
  for (const value of [true, false, null, "true"]) {
    doc.nativeHostPreferences.globals.fields = { "stremiox.catalog.landscapeCards":
      { actor: "11111111-1111-1111-1111-111111111111", clock: 1, value } };
    const view = projectNativeSync(doc);
    assert.equal(JSON.stringify(view), before);
    admit(f, view.profiles.filter(row => row.main));
    const drawer = await player(f, { item: item("tt0371746") });
    assert.equal(!!f.find(".pb-landscape"), value === true);
    const image = f.find(".pb-card img");
    assert.ok(image.src.includes(value === true ? "/background/" : "/poster/"));
    drawer.dispose();
  }
});

test("a delayed collection leaves the already focused related row in place", async t => {
  const f = await fixture();
  let complete;
  t.mock.method(globalThis, "fetch", async url => url.endsWith("/movie/1")
    ? Response.json({ id: 1, belongs_to_collection: { id: 9 } })
    : new Promise(resolve => { complete = resolve; }));
  const drawer = await player(f, { item: item("tmdb:1"), metadataKey: () => "synthetic" });
  const existing = f.find(".pb-rail"), focus = document.activeElement;
  assert.ok(existing.contains(focus));
  complete(Response.json({ id: 9, parts: [{ id: 1, title: "One", release_date: "2010-02-01" },
    { id: 2, title: "Two", release_date: "2011-02-01" }] }));
  await flush();
  assert.equal(f.all(".pb-rail").length, 2);
  assert.equal(f.find(".pb-rail"), existing);
  assert.equal(document.activeElement, focus);
  drawer.dispose();
});

test("OK on a recommendation selects on release, a hold opens options, and losing focus cancels the press", async t => {
  for (const key of ["Enter", "Select", " "]) {
    const f = await fixture();
    const opened = [];
    const drawer = await player(f, { open: item => opened.push(item) });
    const card = f.find(".pb-card");
    const release = () => document.activeElement.dispatchEvent(new FakeEvent("keyup", { key, bubbles: true }));
    let pending;
    t.mock.method(window, "setTimeout", fn => { pending = fn; return 1; });
    t.mock.method(window, "clearTimeout", () => { pending = undefined; });
    assert.equal(drawer.key(keydown(key)), true);
    assert.equal(opened.length, 0);
    card.dispatchEvent(new FakeEvent("blur"));
    assert.equal(pending, undefined);
    release();
    assert.equal(opened.length, 0);
    drawer.key(keydown(key));
    f.find(".pb-strip").dispatchEvent(new FakeEvent("scroll"));
    pending();
    drawer.key(keydown(key, { repeat: true }));
    release();
    assert.equal(document.activeElement, f.find("[data-dismiss-pick]"));
    assert.equal(opened.length, 0);
    drawer.key(keydown("Escape"));
    drawer.key(keydown(key));
    release();
    assert.deepEqual(opened, [first]);
    drawer.dispose();
  }
});

test("episode search keeps the input visible while results update and only scrolls the strip", async () => {
  const f = await fixture(), moves = [];
  Object.getPrototypeOf(f.host).scrollIntoView = function() { moves.push(this.className); };
  const episodes = [{ id: "a", season: 1, episode: 1 }, { id: "b", season: 1, episode: 2 }];
  const drawer = await player(f, { item: item("s", "Film", "series"), episodes: () => episodes, episode: episodes[0],
    watched: () => new Set(), related: async () => [] });
  const field = f.find(".episode-query");
  field.focus();
  field.value = "1";
  moves.length = 0;
  field.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.equal(document.activeElement, field);
  assert.deepEqual(moves, [], "a query cannot scroll the focused field off a short screen");
  drawer.dispose();
});

test("personal scene slots retire with native bindings and legacy main replacements", async () => {
  const f = await fixture(session());
  const { viewerLocal } = await import("./viewerLocal.ts" + f.query);
  const scenes = () => viewerLocal("scene-care");
  const bind = id => f.profiles.mergeSyncedProfiles([{ id, name: "Viewer", main: true }], new Set(["one"]));
  bind("main-a");
  const legacy = scenes();
  assert.ok(legacy);
  f.local.setItem(legacy.key, "{}");
  bind("main-b");
  assert.equal(legacy.current(), false);
  assert.equal(f.local.getItem(legacy.key), null);
  const child = { ...secondary, binding: binding("shared", owner.id) };
  admit(f, [owner, child]);
  const original = scenes();
  f.local.setItem(original.key, "{}");
  admit(f, [{ ...owner, binding: binding("own", "new") }, child]);
  assert.equal(f.local.getItem(original.key), null);
  admit(f, [owner, child]);
  f.local.setItem(scenes().key, "{}");
  admit(f, [owner]);
  assert.equal(f.local.getItem(original.key), null);
  admit(f, [{ ...owner, kids: true }, child]);
  assert.equal(scenes(), null);
});

for (const change of ["rebind", "restricted parent", "removed parent", "rename"]) {
  test("Shared season files after a parent change and restoration · " + change, async () => {
    const f = await fixture(session());
    const { seasonSubtitles } = await import("./seasonSubtitles.ts" + f.query);
    const child = { ...secondary, binding: binding("shared", owner.id) };
    const open = () => seasonSubtitles({ type: "series", id: "tt1234567" }, 1,
      [{ id: "tt1234567:1:1", season: 1, episode: 1 }], () => true);
    admit(f, [owner, child]);
    const season = open();
    const file = new File(["1\n00:00:01,000 --> 00:00:02,000\nTest"], "S1E1.en.srt");
    assert.ok((await season.review([file])).save([1]));
    assert.ok(season.read(1));
    const next = change === "rebind" ? { ...owner, binding: binding("own", "next") } :
      change === "restricted parent" ? { ...owner, kids: true } : { ...owner, name: "Renamed" };
    admit(f, change === "removed parent" ? [child] : [next, child]);
    assert.equal(season.current(), false);
    if (change !== "rename") assert.equal(!!open()?.read(1), false);
    admit(f, [owner, child]);
    assert.equal(!!open()?.read(1), change === "rename");
  });
}

test("Settings reveals readable hidden labels only on request and retains their original private record", async () => {
  const f = await fixture();
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const picks = hiddenRecommendations();
  const title = item("fiction", "Rome &amp;amp; Paris &lt;img&gt;");
  assert.ok(picks.read().hide(title));
  const { renderSettings, disposeSettingsHistory } = await import("../views/settings.ts" + f.query);
  renderSettings(f.host);
  try {
    assert.doesNotMatch(f.host.textContent, /Rome/);
    f.find("[data-manage-picks]").click();
    const row = f.find("#hidden-picks-list");
    assert.match(row.textContent, /Rome & Paris <img>/);
    assert.match(row.querySelector("button").getAttribute("aria-label"), /Rome & Paris <img>/);
    assert.equal(row.querySelector("img"), null);
    assert.equal(picks.read().entries[0].label, title.name);
  } finally { disposeSettingsHistory(); }
});

test("Calendar obeys native parental ceiling", async() => {
  const f = await fixture(session());
  const { projectNativeSync } = await import("./nativeSyncProjection.ts" + f.query);
  const doc = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url), "utf8")).cases[0].document;
  const p = doc.nativeSync.profiles[doc.nativeSync.ownerProfileId].profile;
  const open = (await import("./hiddenRecommendations.ts" + f.query)).hiddenRecommendations;
  const { CINEMETA_URL } = await import("./addon.ts" + f.query);
  const ops = await import("./releaseCalendar.ts" + f.query);
  const alerts = await import("./episodeAlerts.ts" + f.query);
  const provider = {...f.provider, transportUrl: CINEMETA_URL};
  const saved = {...item("tt3333333", "Private title"), released: "2030-01-01", certification: "18"};
  const projectViewer = () => {
    const view = projectNativeSync(doc), row = view.profiles.find(r=>r.main);
    const roster = [{...row, look: {}, restricted:!!(row.locked||row.pending||row.kids)}];
    f.profiles.setNativeProfiles(nativeScope, roster);
    f.local.values.set(selected+"."+nativeScope, row.id);
    f.store.setNativeAccountProjection({...view, scope: nativeScope, profiles: roster, libraryByProfile: {[row.id]:[saved]}, watchlistByProfile: {[row.id]:[]}});
    window.dispatchEvent(new Event("vortx:profile-changed"));
  };
  projectViewer();
  assert.ok(open());
  ops.rememberReleases(provider, [saved], true);
  assert.equal(ops.calendarRows([provider]).length, 1, "unrestricted baseline");
  p.parental = {...p.parental, maturityCeiling: 12};
  projectViewer();
  assert.equal(!!open(), false, "native selection restricted");
  ops.rememberReleases(provider, [saved], true);
  assert.deepEqual([ops.calendarRows([provider]).length, !!alerts.calendarPreferences()], [0, false], "calendar must not show mature titles for restricted profile");
});
