import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent, keydown } from "./fixtures/fakeDom.mjs";

const sample = readFileSync(new URL("./playback-sample.mp4", import.meta.url));
const copy = (change = false) => {
  const bytes = Buffer.from(sample);
  if (change) bytes[bytes.indexOf("mdat") + 10] ^= 1;
  return new File([bytes], "other.mp4", { type: "video/mp4" });
};
const signal = new AbortController().signal;
const movie = { type: "movie", id: "movie-112", name: "Ferry" };
const show = { type: "series", id: "show-308", name: "Roads" };
const videos = ["2024-04-10", "2024-04-17", "2999-01-01"].map((released, i) =>
  ({ id: show.id + ":1:" + (i + 1), season: 1, episode: i + 1, released }));
const library = "vortx.web.library.v1";
const wait = () => new Promise(resolve => setImmediate(resolve));
async function until(read) {
  const deadline = performance.now() + 3_000;
  do {
    if (read()) return read();
    await new Promise(resolve => setTimeout(resolve, 5));
  } while (performance.now() < deadline);
  assert.fail("The requested state did not appear");
}

// Only the two existing object stores. Deliver requests in issue order and
// commit a staged write after the last callback unless the transaction aborts.
function memoryDatabase() {
  const data = { files: new Map(), places: new Map() };
  function transaction() {
    const next = { files: new Map(data.files), places: new Map(data.places) };
    let stopped = false, pending = 0;
    function request(read, result = {}) {
      pending++;
      queueMicrotask(() => {
        if (stopped) return;
        result.result = read();
        result.onsuccess?.();
        if (!--pending && !stopped) { Object.assign(data, next); tx.oncomplete(); }
      });
      return result;
    }
    const tx = {
      abort() { stopped = true; tx.onabort(); },
      objectStore(name) {
        const store = next[name];
        return {
          transaction: tx,
          get: key => request(() => structuredClone(store.get(key))),
          put: (row, key = row.id) => request(() => store.set(key, structuredClone(row))),
          delete: key => request(() => store.delete(key)),
          openCursor() {
            const items = store.entries(), cursor = {};
            function read() {
              const pair = items.next().value;
              return pair && { primaryKey: pair[0], value: structuredClone(pair[1]), continue: () => request(read, cursor) };
            }
            return request(read, cursor);
          },
        };
      },
    };
    return tx;
  }
  globalThis.indexedDB = { open() {
    const request = { result: { transaction, close() {} } };
    queueMicrotask(() => request.onsuccess());
    return request;
  } };
  return data;
}

async function fixture() {
  const { query, local, vault } = await fresh();
  // Model browser object URLs instead of Node's originless blob:nodedata handles.
  location.origin = "https://watch.example.org";
  URL.createObjectURL = () => "blob:" + location.origin + "/" + crypto.randomUUID();
  globalThis.HTMLElement = class extends EventTarget { pause() {} load() {} };
  const dom = createFakeDom({ Base: HTMLElement, createElement(name) {
    if (name === "video") return Object.assign(new EventTarget(), {
      duration: 120, videoWidth: 320, videoHeight: 180, removeAttribute() {}, load() {},
    });
  } });
  globalThis.document = dom.document;
  const create = document.createElement.bind(document);
  document.createElement = name => {
    const node = create(name);
    if (name === "video") Object.defineProperty(node, "src", { set() { queueMicrotask(() => node.onloadeddata?.()); } });
    return node;
  };
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  dom.FakeElement.prototype.replaceChildren = function() { this.textContent = ""; };
  const click = dom.FakeElement.prototype.click;
  dom.FakeElement.prototype.click = function() { if (!this.disabled) { this.onclick?.(); click.call(this); } };
  globalThis.isSecureContext = true;
  globalThis.fetch = () => assert.fail("no catalogue lookup");
  navigator.locks = { request: async (_name, _options, use) => use({}) };
  local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "me", name: "Adult", look: {} }]));
  local.setItem("vortx.web.activeProfile.v1", "me");
  vault.startSessionAuthority();
  const { toggleLibrary } = await import("./store.ts" + query);
  toggleLibrary(movie);
  toggleLibrary(show);
  const data = memoryDatabase();
  const { offlineViewer } = await import("./offlineViewer.ts" + query);
  const { offlineInventory } = await import("./offlineInventory.ts" + query);
  const launch = () => offlineInventory(offlineViewer());
  const inventory = launch();
  const row = await inventory.save(copy(), "Video 01", 0, signal);
  const { rememberContinueEpisodes } = await import("./continueView.ts" + query);
  const remember = (list = videos, current = () => true, meta = show) =>
    rememberContinueEpisodes(show.id, list, list, new Set(), current, undefined, meta);
  remember();
  return { query, inventory, launch, data, local, row, remember };
}

test("the preview rejects nonlocal handles and releases each rejected URL", async t => {
  const { inventory } = await fixture();
  const released = [];
  t.mock.method(URL, "revokeObjectURL", url => released.push(url));
  const invalid = ["https://watch.example.org/test.mp4", "blob:https://watch.example.org.invalid/id",
    "blob:https://watch.example.org/id?query", "blob:https://watch.example.org/id#part"];
  const create = t.mock.method(URL, "createObjectURL");
  for (const url of invalid) {
    create.mock.mockImplementation(() => url);
    await assert.rejects(inventory.save(copy(), "Rejected", 0, signal), /unsupported/);
  }
  assert.deepEqual(released, invalid);
});

test("manual targets are current saved movies and checked individual aired episodes only", async () => {
  const { local, query, remember } = await fixture();
  const { offlineTitles, matchLabels } = await import("./offlineMatches.ts" + query);
  (await import("./store.ts" + query)).toggleLibrary({ ...movie, id: "another" });
  local.setItem(library, JSON.stringify([movie, { ...movie, id: "another" }, movie, show,
    { ...movie, id: "file:///bad" }, { ...movie, name: "private/path", id: "unsafe" },
    { ...movie, type: "channel" }]));
  const choices = offlineTitles(), labels = matchLabels(choices);
  assert.equal(choices.length, 3);
  assert.equal(new Set(choices.map(row => row.name)).size, 3, "same-name editions remain distinguishable");
  assert.equal(labels.size, 4);
  assert.doesNotMatch(JSON.stringify(choices), /movie-112|show-308|another|private|unsafe|2999|E3/);
  const episode = [...labels].find(([, name]) => name.includes("S1 E2"))[0];
  remember(videos.map((v, i) => i === 1 ? { ...v, released: "2024-04-18" } : v));
  assert.equal(matchLabels(offlineTitles()).has(episode), false, "metadata changed under the choice");
  remember(videos, () => false);
  assert.equal(matchLabels(offlineTitles()).size, 2, "expired authority");
  remember([videos[0], videos[0]]);
  assert.equal(matchLabels(offlineTitles()).size, 2, "conflicting inventory");
});

test("a reused series ID needs its own checked Details listing before episodes become available", async () => {
  const { query, remember } = await fixture();
  const { toggleLibrary } = await import("./store.ts" + query);
  const { offlineTitles } = await import("./offlineMatches.ts" + query);
  const replacement = { ...show, name: "Replacement" };
  toggleLibrary(show);
  toggleLibrary(replacement);
  const episodes = () => offlineTitles().find(title => title.name.includes("Replacement")).episodes;
  assert.deepEqual(episodes(), []);
  remember(videos, () => true, replacement);
  assert.equal(episodes().length, 2);
  const { knownAiredEpisodes } = await import("./continueView.ts" + query);
  remember(videos, () => true, { ...replacement, releaseInfo: "2021–" });
  assert.deepEqual(knownAiredEpisodes({ ...replacement, releaseInfo: "2024" }), []);
  assert.doesNotThrow(() => remember(videos, () => true, { ...replacement, name: "Broken\ud800" }));
  assert.deepEqual(episodes(), []);
});

test("merged browser saves cannot grant new choices after relaunch, existing exact matches remain readable", async () => {
  const { query, local, row } = await fixture();
  const { offlineTitles, matchLabels } = await import("./offlineMatches.ts" + query);
  const current = offlineTitles().find(title => title.name.includes("Ferry")).key;
  const enrolled = [{ ...row, match: { current } }];
  (await import("./store.ts" + query)).retirePosterSaves();
  assert.deepEqual(offlineTitles(), []);
  assert.equal(matchLabels(offlineTitles(enrolled)).get(current), "Ferry · Movie");
  local.setItem(library, JSON.stringify([{ ...movie, name: "Another film" }]));
  assert.deepEqual(offlineTitles(enrolled), []);
});

test("matches and undo survive relaunch, isolate cuts, leave bytes and position alone and retire on purge", async () => {
  const { query, inventory, launch, row, data } = await fixture();
  const { offlineTitles, matchLabels } = await import("./offlineMatches.ts" + query);
  const known = () => matchLabels(offlineTitles());
  const labels = known(), valid = key => known().has(key);
  const film = [...labels].find(([, label]) => label.includes("Ferry"))[0];
  const episode = [...labels].find(([, label]) => label.includes("E2"))[0];
  const second = await inventory.save(copy(true), row.title, 9, signal);
  const read = async () => (await launch().list(true)).find(item => item.id === row.id);
  assert.equal(await inventory.reviewCopy(row, signal), "Verified");
  assert.equal(row.match, undefined, "the filename supplies no link");
  await inventory.relink(row, film, valid, signal);
  const matched = await read();
  assert.deepEqual(matched.match, { current: film, undo: null });
  await assert.rejects(inventory.relink(row, episode, valid, signal), "stale previous match");
  await inventory.relink(matched, episode, valid, signal);
  assert.equal((await read()).match.current, episode);
  await launch().relink(await read(), "undo", valid, signal);
  assert.deepEqual((await read()).match, { current: film });
  await launch().relink(await read(), null, valid, signal);
  assert.deepEqual((await read()).match, { current: null, undo: film });
  await launch().relink(await read(), "undo", valid, signal);
  assert.equal((await launch().open(second.id, signal)).item.match, undefined);
  assert.equal((await launch().open(second.id, signal)).item.position, 9);
  assert.deepEqual(Buffer.from(await data.files.get(row.id).file.arrayBuffer()), sample);
  assert.doesNotMatch(JSON.stringify([...data.places.values()]), /Ferry|Roads|movie-112|show-308/);
  await inventory.manage([await read()], "remove", signal);
  const removed = await read();
  await assert.rejects(inventory.reviewCopy(removed, signal));
  await assert.rejects(inventory.relink(removed, episode, valid, signal));
  await assert.rejects(inventory.reconnect(removed, copy(), signal));
  await inventory.manage([removed], "restore", signal);
  assert.equal((await read()).match.current, film);
  await inventory.manage([await read()], "remove", signal);
  await inventory.manage([await read()], "purge", signal);
  await inventory.save(copy(), row.title, 0, signal);
  assert.equal((await read()).match, undefined);
});

test("reconnect checks the full original, including equal-sized replacements and incomplete or missing bytes", async () => {
  const { inventory, launch, data, row } = await fixture();
  const read = async () => (await launch().list())[0];
  const key = "a".repeat(64);
  await inventory.relink(row, key, () => true, signal);
  await inventory.resume(await read(), 12);
  const before = await read();
  await assert.rejects(inventory.reconnect(before, copy(), signal), "a healthy copy cannot be replaced");
  data.files.get(row.id).file = copy(true);
  assert.equal(await inventory.reviewCopy(before, signal), "Changed");
  assert.deepEqual(await inventory.inspect(before, signal), { state: "Changed", verified: 0 });
  await assert.rejects(inventory.relink(before, null, () => true, signal));
  await assert.rejects(inventory.reconnect(before, copy(true), signal));
  assert.equal(await inventory.reviewCopy(before, signal), "Changed");
  data.files.get(row.id).file = new Blob([sample.subarray(0, 64)], { type: "video/mp4" });
  assert.equal(await inventory.reviewCopy(await read(), signal), "Incomplete");
  await assert.rejects(inventory.reconnect(before, copy(), signal), "stale observed row");
  delete data.files.get(row.id).file;
  const missing = await read();
  assert.equal(await inventory.reviewCopy(missing, signal), "Missing");
  await assert.rejects(inventory.reconnect(missing, copy(), AbortSignal.abort()));
  await assert.rejects(inventory.reconnect(missing, new File([sample], "bad.m3u8"), signal));
  assert.equal(data.files.get(row.id).file, undefined);
  await inventory.reconnect(missing, copy(), signal);
  const restored = await launch().open(row.id, signal);
  assert.equal(restored.item.position, 12);
  assert.equal(restored.item.title, row.title);
  assert.equal(restored.item.match.current, key);
  assert.equal(restored.file instanceof File, false);
});

test("a cancelled, revoked, contested or stale repair cannot publish an association", async () => {
  const { inventory, row, local, data } = await fixture();
  const change = (valid = () => true, stop = signal) => inventory.relink(row, "b".repeat(64), valid, stop);
  await assert.rejects(change(() => false));
  const controller = new AbortController();
  const pending = change(() => true, controller.signal);
  controller.abort();
  await assert.rejects(pending);
  const locks = navigator.locks;
  navigator.locks = { request: async (_name, _options, use) => use(null) };
  await assert.rejects(change());
  navigator.locks = locks;
  const revoked = change();
  local.setItem("vortx.web.activeProfile.v1", "other");
  await assert.rejects(revoked);
  assert.equal(data.places.size, 1);
  assert.equal(data.places.get(row.id), 0);
});

test("Offline repair uses deliberate selections, keeps file keys out of markup, supports Back and rejects a stale listing", async t => {
  const { inventory, local, query, row } = await fixture();
  const { renderOffline } = await import("../views/offline.ts" + query);
  const host = document.body.appendChild(document.createElement("main"));
  const find = name => host.querySelector("[data-offline-" + name + "]");
  const dispose = renderOffline(host);
  t.after(dispose);
  await until(() => find("play"));
  assert.ok(find("repair"), "each authorized copy needs a repair action");
  const edit = async () => {
    find("repair").click();
    await until(() => find("title"));
    assert.equal(find("apply").disabled, true);
    assert.doesNotMatch(host.innerHTML, new RegExp(row.id + "|show-308|movie-112"));
  };
  await edit();
  assert.match(host.textContent, /history unknown/i);
  const cancel = find("cancel");
  assert.equal(document.activeElement, cancel);
  cancel.dispatchEvent(keydown("Escape"));
  assert.equal(find("title"), null);
  assert.equal(document.activeElement, find("repair"));
  await edit();
  function choose(name, index) {
    const select = find(name);
    select.value = String(index);
    select.onchange();
  }
  choose("title", 1);
  assert.equal(find("apply").disabled, true);
  choose("episode", 1);
  assert.equal(find("apply").disabled, false);
  find("apply").click();
  await until(() => !find("shelf").hidden && host.textContent.includes("S1 E2"));
  assert.ok((await inventory.list())[0].match.current);
  await edit();
  choose("title", 0);
  const apply = find("apply");
  local.setItem(library, JSON.stringify([show]));
  apply.click();
  await until(() => !find("shelf").hidden);
  assert.match(host.textContent, /S1 E2/);
  assert.doesNotMatch(host.textContent, /Ferry/);
  await edit();
  window.dispatchEvent(new Event("vortx:profile-changed"));
  assert.doesNotMatch(host.textContent, /Roads|Video 01/);
  apply.click();
  assert.equal(find("shelf"), null);
});

test("desktop repair keeps a changed copy blocked after cancellation or a wrong file and reconnects the exact original", async t => {
  const { inventory, query, row, data } = await fixture();
  const { offlineTitles } = await import("./offlineMatches.ts" + query);
  const key = offlineTitles().find(title => title.name.includes("Ferry")).key;
  await inventory.relink(row, key, () => true, signal);
  globalThis.__TAURI__ = { core: { invoke() { assert.fail("no shell access"); } } };
  t.after(() => { delete globalThis.__TAURI__; });
  const { renderOffline } = await import("../views/offline.ts" + query);
  const host = document.body.appendChild(document.createElement("main"));
  const find = name => host.querySelector("[data-offline-" + name + "]");
  data.files.get(row.id).file = copy(true);
  const dispose = renderOffline(host);
  t.after(dispose);
  await until(() => find("repair"));
  find("repair").click();
  await until(() => find("original"));
  assert.match(find("prompt").textContent, /File changed/);
  assert.doesNotMatch(find("prompt").textContent, /Matched to Ferry/);
  assert.match(find("prompt").textContent, /Original file.*Ferry/);
  assert.equal(find("title"), null);
  const old = find("original");
  find("reconnect").click();
  old.dispatchEvent(new FakeEvent("cancel"));
  assert.equal(document.activeElement, find("reconnect"));
  find("cancel").click();
  await until(() => !find("shelf").hidden && !find("review").disabled);
  assert.equal(!!find("play"), false, "the changed copy was just rejected");
  assert.match(find("list").textContent, /changed/i);
  assert.doesNotMatch(find("list").textContent, /Matched to Ferry/);
  old.files = [copy()];
  old.onchange();
  await wait();
  await assert.rejects(inventory.open(row.id, signal));
  async function reconnect(file) {
    find("repair").click();
    const picker = await until(() => find("original"));
    find("reconnect").click();
    picker.files = [file];
    picker.onchange();
    await until(() => !find("shelf").hidden && find("status").textContent);
    assert.equal(document.activeElement, find("repair"));
  }
  await reconnect(copy(true));
  assert.equal(!!find("play"), false);
  assert.match(find("status").textContent, /exact original/);
  await reconnect(copy());
  assert.ok(find("play"));
  assert.match(find("status").textContent, /reconnected/);
  assert.match(find("list").textContent, /Matched to Ferry/);
  assert.doesNotMatch(host.innerHTML, /other\.mp4/);
  assert.equal((await inventory.open(row.id, signal)).item.title, row.title);
});

test("only an explicit file picker can survive hiding, and reconnect waits for foreground and current access", async t => {
  const { inventory, query, row, data, local } = await fixture();
  const { renderOffline } = await import("../views/offline.ts" + query);
  const host = document.body.appendChild(document.createElement("main"));
  const find = name => host.querySelector("[data-offline-" + name + "]");
  const visible = value => {
    document.hidden = !value;
    document.dispatchEvent(new FakeEvent("visibilitychange"));
  };
  data.files.get(row.id).file = copy(true);
  t.after(renderOffline(host));
  await until(() => find("repair"));
  find("repair").click();
  await until(() => find("original"));
  visible(false);
  assert.equal(find("original"), null, "a normal background transition closes the editor");
  visible(true);
  await until(() => !find("review").disabled);
  for (const order of ["visible-first", "file-first", "revoked"]) {
    find("repair").click();
    const picker = await until(() => find("original"));
    find("reconnect").click();
    visible(false);
    assert.ok(picker.isConnected);
    if (order === "visible-first") visible(true);
    const before = data.files.get(row.id);
    picker.files = [copy()];
    picker.onchange();
    if (order !== "visible-first") {
      await wait();
      assert.equal(data.files.get(row.id), before);
      if (order === "revoked") local.setItem("vortx.web.activeProfile.v1", "other");
      visible(true);
    }
    if (order === "revoked") {
      await wait();
      assert.equal(find("shelf"), null);
      assert.equal(data.files.get(row.id), before);
      break;
    }
    await until(() => !find("shelf").hidden && !find("review").disabled);
    assert.equal(await inventory.reviewCopy((await inventory.list())[0], signal), "Verified");
    data.files.get(row.id).file = copy(true);
  }
});

test("no permission or shell fallback on TV, restricted viewers or storage without cross-tab protection", async t => {
  const { query, local } = await fixture();
  const { renderOffline } = await import("../views/offline.ts" + query);
  const host = document.body.appendChild(document.createElement("main"));
  const find = name => host.querySelector("[data-offline-" + name + "]");
  navigator.locks = undefined;
  const dismiss = renderOffline(host);
  await until(() => find("repair"));
  find("repair").click();
  await until(() => find("prompt").textContent.includes("across tabs"));
  assert.equal(find("apply"), null);
  assert.equal(find("reconnect"), null);
  dismiss();
  globalThis.indexedDB.open = () => assert.fail("access denied");
  document.documentElement.classList.add("tv");
  const closeTV = renderOffline(host);
  assert.match(host.textContent, /TV/);
  assert.equal(find("repair"), null);
  assert.equal(find("import"), null);
  closeTV();
  document.documentElement.classList.remove("tv");
  local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "me", name: "Child", look: {}, kids: true }]));
  t.after(renderOffline(host));
  assert.equal(find("repair"), null);
  assert.equal(find("import"), null);
  assert.match(host.textContent, /unlocked adult/);
});

test("a duplicate import returns the real position and verified match, with the same key and no new history", async () => {
  const { row, inventory } = await fixture();
  await inventory.relink(row, "c".repeat(64), () => true, signal);
  await inventory.resume(row, 27);
  const saved = await inventory.save(copy(), "New label", 0, signal);
  assert.deepEqual(saved, (await inventory.list())[0]);
  assert.equal(saved.position, 27);
  assert.equal(saved.match.current, "c".repeat(64));
});

test("the local player shows a reconfirmed link, drops a retired label and never follows a stale association", async t => {
  const { query, inventory, row, local } = await fixture();
  const { offlineTitles } = await import("./offlineMatches.ts" + query);
  const key = offlineTitles().find(row => row.name.includes("Ferry")).key;
  await inventory.relink(row, key, () => true, signal);
  const { renderOffline } = await import("../views/offline.ts" + query);
  const host = document.body.appendChild(document.createElement("main"));
  const find = name => host.querySelector("[data-offline-" + name + "]");
  const dispose = renderOffline(host);
  t.after(dispose);
  await until(() => find("play"));
  const first = find("play");
  await inventory.relink((await inventory.list())[0], null, () => true, signal);
  first.click();
  await until(() => find("stop") || first !== find("play"));
  assert.equal(!!find("stop"), false, "a changed match needs a fresh press");
  assert.equal(!!find("match"), false);
  find("repair").click();
  await until(() => find("undo"));
  find("undo").click();
  await until(() => find("match") && !find("shelf").hidden);
  find("play").click();
  await until(() => find("stop"));
  assert.match(find("player").textContent, /Ferry/);
  local.removeItem(library);
  window.dispatchEvent(new Event("vortx:library-changed"));
  assert.doesNotMatch(host.textContent, /Ferry/);
  find("stop").click();
  await until(() => !find("shelf").hidden && !find("review").disabled);
  assert.match(find("list").textContent, /Match unverified/);
});
