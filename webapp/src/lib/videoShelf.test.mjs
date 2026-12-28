import { test } from "node:test";
import assert from "node:assert/strict";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";
import { seedOwned, session, Storage } from "./auth-adoption.fixtures.mjs";

const vid = "AA_b-12CD34", channel = "UC" + "a".repeat(22), list = "PL" + "b".repeat(10);
const site = "https://www.youtube.com/", watch = site + "watch?v=" + vid;
const active = "vortx.web.activeProfile.v1", roster = "vortx.web.profiles.v1";
let realm = 0;

test("only exact official targets survive, with sharing parameters discarded", async () => {
  const { parseVideoLink, videoLink } = await import("./videoShelf.ts");
  for (const [source, kind, id, clean] of [
    [vid, "video", vid, watch], [watch + "&si=share&feature=shared", "video", vid, watch],
    ["https://youtu.be/" + vid + "?t=54&si=secret", "video", vid, watch],
    ["https://m.youtube.com/shorts/" + vid, "video", vid, watch],
    ["https://youtube.com/live/" + vid + "?utm_source=share", "video", vid, watch],
    [site + "channel/" + channel, "channel", channel, site + "channel/" + channel],
    [site + "@A.b-c_1", "channel", "@A.b-c_1", site + "@A.b-c_1"],
    [site + "playlist?list=" + list + "&si=share", "playlist", list, site + "playlist?list=" + list],
  ]) {
    const ref = parseVideoLink(source);
    assert.deepEqual(ref, { kind, id });
    assert.equal(videoLink(ref), clean);
  }
  for (const bad of [undefined, null, {}, [vid], vid + "\n", " " + vid, vid + "0", vid.slice(1),
    "https://youtu.be:443/" + vid, "http://youtu.be/" + vid, "https://www.youtu.be/" + vid,
    "https://youtu.be@evil.invalid/" + vid, "https://evil.invalid@youtube.com/watch?v=" + vid,
    "https://www.youtube.com.evil.invalid/watch?v=" + vid, "https://youtube.com\\@other/watch?v=" + vid,
    "https://youtubｅ.com/watch?v=" + vid, "https://music.youtube.com/watch?v=" + vid,
    site + "x/../watch?v=" + vid, site + "watch?%76=" + vid, site + "watch?v=%41" + vid.slice(1),
    watch + "&v=" + vid, watch + "&V=" + vid, watch + "&list=" + list, watch + "&redirect=other",
    watch + "&t=0&t=1", watch + "&si=x%0d", watch + "#", watch + "#t=32", watch + "\r",
    watch + "\u202e", site + "watch?v=" + vid.slice(1) + "ſ", site + "shorts/" + vid + "?v=" + vid,
    site + "playlist?list=" + list + "&list=" + list, site + "playlist?list=RD" + vid, site + "playlist?list=PL" + vid.repeat(6),
    site + "channel/" + channel.slice(1), site + "@ab", site + "@" + "a".repeat(31), site + "embed/" + vid]) {
    assert.equal(parseVideoLink(bad), undefined, String(bad));
  }
  for (const target of [{ kind: "video", id: vid + "#x" }, { kind: "video", id: [vid] },
    { kind: "playlist", id: vid }, { kind: "url", id: watch }, { kind: "channel", id: "//host.invalid" }]) {
    assert.equal(videoLink(target), undefined);
  }
});

async function page({ viewer = "a", account, byte, tv, desktop, local = new Storage(), restricted } = {}) {
  const query = "?auth-fixture=videos" + ++realm;
  globalThis.HTMLElement = class {};
  const doc = globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  doc.querySelector = selector => doc.documentElement.querySelector(selector);
  doc.body.innerHTML = '<main id="main"></main>';
  if (tv) doc.documentElement.classList.add("tv");
  const host = doc.getElementById("main"), opens = [], copies = [];
  globalThis.window = Object.assign(new EventTarget(), { open: (...args) => opens.push(args), setTimeout, clearTimeout });
  globalThis.matchMedia = () => ({ matches: false });
  globalThis.location = { hash: "#/library", origin: desktop ? "https://web.vortx.tv" : "https://example.invalid", search: "" };
  globalThis.__TAURI__ = desktop ? { core: { invoke() { assert.fail("no media bridge calls"); } } } : undefined;
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: {
    clipboard: { writeText: async text => copies.push(text) } } });
  globalThis.fetch = () => assert.fail("no network requests");
  globalThis.localStorage = local;
  globalThis.sessionStorage = new Storage();
  local.values.set(roster, JSON.stringify([{ id: "a", name: "Adult" }, { id: "b", name: "Other" },
    { id: "k", name: "Child", kids: true }, { id: "r", name: "Restricted", restricted: true }]));
  local.values.set(active, viewer);
  if (account) seedOwned(session(account, byte));
  const vault = await import("./vault.ts" + query);
  vault.startSessionAuthority();
  const store = await import("./store.ts" + query);
  const profiles = await import("./profiles.ts" + query);
  const { renderLibrary, disposeLibrary } = await import("../views/library.ts" + query);
  const project = patch => {
    const profile = { id: "a", main: true, name: "Adult", binding: "binding-1", look: {}, restricted: false, ...patch };
    const view = { scope: "account." + account, profiles: [profile], watchlistByProfile: {}, libraryByProfile: {},
      watchRemovalsByProfile: {}, continueByProfile: {}, addonsByProfile: {} };
    profiles.setNativeProfiles(view.scope, view.profiles);
    store.setNativeAccountProjection(view);
  };
  if (account) project(restricted);
  const find = selector => host.querySelector("#video-shelf " + selector);
  const button = (name, i = 0) => host.querySelectorAll('#video-shelf [data-video-op="' + name + '"]')[i];
  function click(name, i) {
    const control = button(name, i);
    assert.ok(control && !control.disabled && !control.closest("[hidden]"), name + " is available");
    control.focus();
    control.click();
  }
  function add(value = vid, label = "Local title") {
    find("[data-video-input]").value = value;
    find("[data-video-label]").value = label;
    click("add");
  }
  const titles = group => host.querySelectorAll('#video-shelf [data-video-group="' + group + '"] [data-video-title]').map(el => el.textContent);
  const key = () => [...local.values.keys()].find(k => k.startsWith("vortx.web.videos."));
  const render = () => renderLibrary(host);
  render();
  return { host, local, render, find, button, click, add, titles, key, opens, copies, disposeLibrary, query, profiles, project };
}

test("Library saves only on request and opens a reconstructed link on a separate explicit action", async () => {
  const f = await page();
  assert.equal(f.key(), undefined);
  f.click("toggle");
  for (const [input, label] of [["not-a-link", ""], [vid, "foo\u202e"], [vid, watch], [vid, "x".repeat(81)], [vid, "token=secret"], [vid, "\ud800"]]) {
    f.add(input, label);
    assert.equal(f.key(), undefined);
    assert.ok(f.find('[role="status"]').textContent);
  }
  f.add(watch + "&si=discard", "River & Sky");
  f.add(vid, "Duplicate");
  assert.deepEqual(f.titles("saved"), ["River & Sky"]);
  assert.deepEqual(f.local.writes, [["set", f.key()]]);
  assert.doesNotMatch(f.local.getItem(f.key()), /https|discard|Duplicate|watch\?|youtube/i);
  assert.deepEqual(f.opens, []);
  f.click("open");
  assert.deepEqual(f.opens, [[watch, "_blank", "noopener,noreferrer"]]);
  assert.equal(f.local.writes.length, 1);
  f.click("link");
  assert.ok(f.host.textContent.includes(watch));
  f.click("copy");
  assert.deepEqual(f.copies, [watch]);
  f.disposeLibrary();
  assert.doesNotMatch(f.host.textContent, /River|youtube\.com/);
});

test("saved, queue, channels and playlists stay separate, sortable, searchable and removable", async () => {
  const f = await page();
  f.click("toggle");
  f.add(vid, "First");
  f.add("BB_b-12CD34", "Second");
  f.add(site + "@Maker", "Maker");
  f.add(site + "playlist?list=" + list, "Summer");
  assert.deepEqual(f.titles("channel"), ["Maker"]);
  assert.deepEqual(f.titles("playlist"), ["Summer"]);
  f.click("queue");
  f.click("queue", 1);
  assert.deepEqual(f.titles("next"), ["First", "Second"]);
  assert.deepEqual(f.titles("saved"), []);
  f.click("down");
  assert.deepEqual(f.titles("next"), ["Second", "First"]);
  assert.equal(f.find('[data-video-group="next"] [data-video-op="pin"]'), null);
  f.click("up");
  assert.deepEqual(f.titles("next"), ["First", "Second"]);
  f.render();
  assert.doesNotMatch(f.host.textContent, /Maker|Summer/);
  f.click("toggle");
  assert.deepEqual(f.titles("next"), ["First", "Second"]);
  const search = f.find("[data-video-search]");
  search.value = "maKe";
  search.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.deepEqual(f.titles("channel"), ["Maker"]);
  assert.deepEqual(f.titles("next"), []);
  f.click("remove");
  f.click("cancel");
  assert.deepEqual(f.titles("channel"), ["Maker"]);
  f.click("remove");
  f.click("confirm");
  assert.deepEqual(f.titles("channel"), []);
  f.click("clear");
  f.click("confirm");
  assert.equal(f.key(), undefined);
});

test("blocked viewers and a changed or deleted local profile cannot see or activate old controls", async () => {
  for (const viewer of ["k", "r", "missing"]) assert.equal((await page({ viewer })).button("toggle"), undefined);
  const f = await page({ viewer: "b" });
  f.click("toggle");
  f.add();
  const key = f.key(), stale = f.button("open");
  f.local.values.set(active, "a");
  stale.click();
  assert.doesNotMatch(f.host.textContent, /Local title/);
  window.dispatchEvent(new Event("vortx:profile-changed"));
  f.render();
  f.click("toggle");
  assert.deepEqual(f.titles("saved"), []);
  f.local.values.set(active, "b");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  stale.click();
  assert.deepEqual(f.opens, []);
  f.local.values.set(active, "a");
  f.profiles.deleteProfile("b");
  assert.equal(f.local.getItem(key), null);
});

test("account generation, binding, active projection and inherited restrictions gate the shelf", async () => {
  for (const restricted of [{ locked: true }, { pending: true }, { restricted: true }, { kids: true },
    { binding: JSON.stringify({ account: { kind: "shared", value: "unknown" } }) }]) {
    const f = await page({ account: "owner", restricted });
    assert.equal(f.button("toggle"), undefined);
  }
  const f = await page({ account: "owner", byte: 7 });
  f.click("toggle");
  f.add();
  const key = f.key(), saved = f.local.getItem(key);
  f.disposeLibrary();
  for (const [account, byte] of [["another", 7], ["owner", 9]]) {
    const g = await page({ account, byte, local: f.local });
    g.click("toggle");
    assert.deepEqual(g.titles("saved"), []);
    g.disposeLibrary();
  }
  const h = await page({ account: "owner", byte: 7 });
  h.local.values.set(key, saved);
  h.click("toggle");
  assert.deepEqual(h.titles("saved"), ["Local title"]);
  h.project({ binding: "replacement" });
  window.dispatchEvent(new Event("vortx:account-sync-changed"));
  assert.equal(h.local.getItem(key), null);
  assert.doesNotMatch(h.host.textContent, /Local title/);
});

test("damaged records, stale revisions, page departure and write failures cannot expose or overwrite a shelf", async () => {
  const f = await page();
  f.click("toggle");
  f.add();
  const key = f.key(), initial = f.local.getItem(key), record = JSON.parse(initial);
  const stale = f.button("open");
  f.local.values.set(key, "changed");
  stale.click();
  assert.deepEqual(f.opens, []);
  for (const raw of ["{", " ".repeat(66000), ...[
    { ...record, owner: "other" }, { ...record, entries: [...record.entries, ...record.entries] },
    ...[{ id: vid + "\n" }, { url: watch }, { label: watch }, { label: "<script>" }, { kind: "script" }, { pinned: 1 }]
      .map(patch => ({ ...record, entries: [{ ...record.entries[0], ...patch }] })),
  ].map(value => JSON.stringify(value))]) {
    f.local.values.set(key, raw);
    f.render();
    f.click("toggle");
    assert.equal(f.button("open"), undefined);
    assert.equal(f.local.getItem(key), raw);
    assert.doesNotMatch(f.host.textContent, /Local title/);
  }
  f.local.values.set(key, initial);
  f.render();
  f.click("toggle");
  f.local.fault = (op, k) => { if (op === "before-set" && k === key) throw Error("full"); };
  f.add("BB_b-12CD34", "Unsaved");
  assert.equal(f.local.getItem(key), initial);
  assert.doesNotMatch(f.host.textContent, /Unsaved/);
  assert.equal(f.find("[data-video-label]").value, "Unsaved", "a full device should allow a retry");
  window.dispatchEvent(new Event("pagehide"));
  assert.doesNotMatch(f.host.textContent, /Local title/);
});

test("desktop and TV offer a local link without opening the shell, and Back unwinds the disclosure", async () => {
  for (const mode of [{ tv: true }, { desktop: true }]) {
    const f = await page(mode);
    f.click("toggle");
    f.add();
    assert.equal(f.button("open"), undefined);
    f.click("link");
    assert.ok(f.host.textContent.includes(watch));
    assert.deepEqual(f.opens, []);
    if (mode.tv) {
      const { controllerNavigate } = await import("./tvnav.ts" + f.query);
      assert.equal(controllerNavigate("back"), true);
      assert.equal(f.button("copy"), undefined);
      assert.equal(controllerNavigate("back"), true);
    } else {
      f.button("cancel").dispatchEvent(keydown("Escape"));
      f.button("close").dispatchEvent(keydown("Escape"));
    }
    assert.equal(document.activeElement, f.button("toggle"));
    assert.doesNotMatch(f.host.textContent, /Local title|youtube\.com/);
  }
});

test("held keys and interrupted clipboard writes cannot activate another target or restore old links", async () => {
  const f = await page();
  f.click("toggle");
  f.add();
  const held = keydown("Enter", { repeat: true });
  f.button("open").dispatchEvent(held);
  assert.equal(held.defaultPrevented, true);
  f.click("link");
  let resolve;
  navigator.clipboard.writeText = () => new Promise(done => { resolve = done; });
  f.click("copy");
  window.dispatchEvent(new Event("vortx:profile-changed"));
  resolve();
  await new Promise(setImmediate);
  assert.doesNotMatch(f.host.textContent, /Local title|youtube\.com|copied/);
});

test("a change from another tab clears the old link and allows the same viewer to reopen the latest shelf", async () => {
  const f = await page();
  f.click("toggle");
  f.add();
  f.click("link");
  const key = f.key();
  f.local.values.delete(key);
  window.dispatchEvent(Object.assign(new Event("storage"), { key }));
  assert.doesNotMatch(f.host.textContent, /Local title|youtube\.com/);
  f.click("toggle");
  assert.deepEqual(f.titles("saved"), []);
});

test("TV renders an on-device QR only after explicit handoff and tears it down on profile change", async () => {
  const f = await page({ tv: true });
  const create = document.createElement.bind(document);
  let pixels;
  document.createElement = tag => {
    const element = create(tag);
    if (tag === "canvas") element.getContext = () => ({
      createImageData: (w, h) => ({ data: new Uint8ClampedArray(w * h * 4) }), clearRect() {},
      putImageData: image => { pixels = image.data; },
    });
    return element;
  };
  f.click("toggle");
  f.add(watch + "&si=discard");
  assert.equal(pixels, undefined);
  f.click("link");
  for (let i = 0; i < 20 && !pixels; i++) await new Promise(setImmediate);
  assert.equal(f.find("canvas")?.getAttribute("role"), "img");
  assert.equal(pixels.length, 320 * 320 * 4);
  assert.ok(pixels.some(value => value === 0) && pixels.some(value => value === 255));
  assert.ok(f.host.textContent.includes(watch));
  assert.doesNotMatch(f.host.textContent, /discard/);
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.equal(f.find("canvas"), null);
  assert.doesNotMatch(f.host.textContent, /youtube\.com/);
});

test("detached confirmation and copy controls cannot act after closing Videos, even before a profile event", async () => {
  const f = await page();
  f.click("toggle");
  f.add();
  f.click("link");
  const staleCopy = f.button("copy");
  f.click("close");
  staleCopy.click();
  assert.deepEqual(f.copies, []);
  f.click("toggle");
  f.click("clear");
  const staleClear = f.button("confirm");
  f.click("close");
  staleClear.click();
  assert.ok(f.key());
  f.click("toggle");
  f.click("remove");
  f.local.values.set(active, "b");
  f.click("cancel");
  assert.doesNotMatch(f.host.textContent, /Local title/);
});

test("sharing keys have bounded ASCII values, no duplicates and a 1024 character total limit", async () => {
  const { parseVideoLink, videoLink } = await import("./videoShelf.ts");
  for (const param of ["si", "feature", "t", "start", "pp", "ab_channel", "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content"]) {
    const prefix = watch + "&" + param + "=";
    for (const value of ["a", "ABC.1-2_" + "q".repeat(248)]) {
      const row = parseVideoLink(prefix + value);
      assert.ok(row, param);
      assert.equal(videoLink(row), watch);
    }
    for (const value of ["", "a".repeat(257), "a&" + param + "=abc", "x?", "é", "x/y", "x+y", "a=b"]) {
      assert.equal(parseVideoLink(prefix + value), undefined, param);
    }
  }
  const prefix = watch + "&si=" + "x".repeat(256) + "&pp=" + "x".repeat(256) + "&start=" + "x".repeat(256) + "&ab_channel=";
  const exact = prefix.padEnd(1024, "y");
  assert.equal(videoLink(parseVideoLink(exact)), watch);
  assert.equal(parseVideoLink(exact + "z"), undefined);
});

test("only channel handles deduplicate ignoring case and labels obey the same limits in forms and storage", async () => {
  const f = await page();
  f.click("toggle");
  for (const label of ["abc/def", "abc\\def", "url www.EXAMPLE", "Token =x", "AUTH=foo", "passWORD  =x", "Key =",
    "JavaScript:alert", "magnet:x", "FILE:x", "data:x", "a<b", "a>b", "😀".repeat(41), "a\u00adb", "\u2029",
    "a\u061cb", "\uFEFFhello", "x\t", "\u0000", "a\u2028b", "a\u{e0020}b"]) {
    f.add(vid, label);
    assert.equal(f.key(), undefined, label);
  }
  f.add(vid, "  First  ");
  f.add(vid.toLowerCase(), "😀".repeat(40));
  f.add(site + "@Caps", "Channel");
  f.add(site + "@cAPS", "Duplicate");
  f.add(site + "channel/" + channel, "Lower");
  f.add(site + "channel/" + channel.toUpperCase(), "Upper");
  f.add(site + "playlist?list=" + list, "Playlist");
  f.add(site + "playlist?list=" + list.toUpperCase(), "Other playlist");
  assert.deepEqual(f.titles("saved"), ["First", "😀".repeat(40)]);
  assert.deepEqual(f.titles("channel"), ["Channel", "Lower", "Upper"]);
  assert.deepEqual(f.titles("playlist"), ["Playlist", "Other playlist"]);
  const record = JSON.parse(f.local.getItem(f.key()));
  record.entries.push({ ...record.entries[2], id: "@CAPS" });
  f.local.values.set(f.key(), JSON.stringify(record));
  f.render();
  f.click("toggle");
  assert.equal(f.button("open"), undefined);
  assert.doesNotMatch(f.host.textContent, /First|Lower|Upper/);
});

test("pin toggles leave stored order stable and enqueuing a pinned video always appends it unpinned", async () => {
  const f = await page();
  f.click("toggle");
  f.add(vid, "One");
  f.add("BB_b-12CD34", "Two");
  f.add("CC_b-12CD34", "Three");
  f.click("pin", 1);
  assert.deepEqual(f.titles("saved"), ["Two", "One", "Three"]);
  f.click("pin", 0);
  assert.deepEqual(f.titles("saved"), ["One", "Two", "Three"]);
  f.click("queue", 0);
  f.click("pin", 1);
  f.click("queue", 1);
  assert.deepEqual(f.titles("next"), ["One", "Three"]);
  const record = JSON.parse(f.local.getItem(f.key()));
  const queued = record.entries.filter(row => row.queued);
  assert.ok(queued.every(row => !row.pinned));
  queued[1].pinned = true; // A queue saved before the queue stopped using pins.
  f.local.values.set(f.key(), JSON.stringify(record));
  f.render();
  f.click("toggle");
  assert.deepEqual(f.titles("next"), ["One", "Three"]);
  assert.equal(f.find('[data-video-group="next"] [data-video-op="pin"]'), null);
  f.click("down");
  assert.deepEqual(f.titles("next"), ["Three", "One"]);
  f.click("queue", 0);
  f.click("queue", 2);
  assert.deepEqual(f.titles("next"), ["One", "Three"]);
});

test("clearing unreadable entries needs a confirmed, unchanged and positively attributed snapshot", async () => {
  const f = await page();
  f.click("toggle");
  f.add();
  const key = f.key(), good = f.local.getItem(key), record = JSON.parse(good);
  const bad = JSON.stringify({ owner: record.owner, entries: [{ ...record.entries[0], label: "invalid/label" }] });
  function reopen(raw) {
    f.local.values.set(key, raw);
    f.render();
    f.click("toggle");
    assert.equal(f.button("open"), undefined);
    assert.equal(f.button("add"), undefined);
    assert.doesNotMatch(f.host.textContent, /invalid\/label|Local title/);
  }
  for (const value of ["{", " ".repeat(65537), JSON.stringify({ owner: "other", entries: [] }),
    JSON.stringify({ ...record, schema: 2 }), bad.replace("{", '{"owner":"different",')]) {
    reopen(value);
    assert.equal(f.button("clear"), undefined);
    assert.equal(f.local.getItem(key), value);
  }
  reopen(bad);
  f.click("clear");
  f.click("cancel");
  assert.equal(f.local.getItem(key), bad);
  f.click("clear");
  f.local.values.set(key, good);
  f.click("confirm");
  assert.equal(f.local.getItem(key), good);
  reopen(bad);
  f.click("clear");
  f.local.values.set(active, "b");
  f.click("confirm");
  assert.equal(f.local.getItem(key), bad);
  f.local.values.set(active, "a");
  reopen(bad);
  f.click("clear");
  f.click("confirm");
  assert.equal(f.local.getItem(key), null);
  f.click("toggle");
  assert.deepEqual(f.titles("saved"), []);
});

test("exactly 100 records fit and an overflow leaves the original collection intact", async () => {
  const f = await page();
  const { videoShelf } = await import("./videoShelf.ts" + f.query);
  const file = videoShelf().read();
  const rows = Array.from({ length: 101 }, (_, index) => ({
    kind: "video", id: String(index).padStart(11, "A"), label: "Title " + index, queued: false, pinned: false,
  }));
  assert.equal(file.save(rows.slice(0, 100)), true);
  const full = f.local.getItem(f.key());
  assert.equal(file.save(rows), false);
  assert.equal(f.local.getItem(f.key()), full);
  assert.equal(videoShelf().read().entries.length, 100);
});
