import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { createFakeDom } from "../lib/fixtures/fakeDom.mjs";

// The web Library's "Your MDBList lists" section, rendered into a small DOM. Only the profile scope, the saved
// key, the poster card and the network are fixtures; the MDBList client is the real one. No network: every
// request is recorded and answered from test-fixtures/mdblist-user-lists.json.
const fixture = JSON.parse(readFileSync(new URL("../../../test-fixtures/mdblist-user-lists.json", import.meta.url), "utf8"));
const mocks = {
  "../lib/store": `export const profileLocalKey=(base)=>globalThis.mdblistView.scope===null?null:globalThis.mdblistView.scope+":"+base;`,
  "../lib/settings": `export const getSettings=()=>({mdblistKey:globalThis.mdblistView.key});`,
  "./board": `export const posterCard=(item)=>'<div class="card" role="listitem">'+item.id+'</div>';`,
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL && new URL(context.parentURL).pathname.endsWith("/views/mdblistLists.ts") && mocks[specifier]) {
    return { url: `data:text/javascript,${encodeURIComponent(mocks[specifier])}`, shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });

globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: globalThis.HTMLElement });
globalThis.document = dom.document;
const store = new Map();
globalThis.localStorage = { getItem: (k) => store.get(k) ?? null, setItem: (k, v) => store.set(k, String(v)), removeItem: (k) => store.delete(k) };
const flush = async () => { for (let i = 0; i < 20; i += 1) await new Promise((resolve) => setImmediate(resolve)); };
let realm = 0;

/** A fresh copy of the view (its memory cache starts empty) and a fetch that records every request. */
async function setup({ scope = "profile-a", key = "KEY", answer } = {}) {
  globalThis.mdblistView = { scope, key };
  const requests = [];
  globalThis.fetch = (url, init) => { requests.push(new URL(url)); return answer(url, init); };
  const view = await import(`./mdblistLists.ts?case=${++realm}`);
  return { view, requests };
}

/** What the Library does on every render: fresh markup with the placeholder, then mount. */
function renderLibrary(view, host) {
  host.innerHTML = `<div class="board"><p>Library</p>${view.mdblistSectionHtml()}</div>`;
  view.mountMdblistLists(host);
  return host.querySelector("#mdblist-lists");
}

function libraryHost() {
  const host = dom.document.createElement("div");
  dom.document.body.appendChild(host);
  return host;
}

const myListsResponse = () => {
  const spec = fixture.myLists;
  return { status: spec.status, type: "basic", headers: new Headers(spec.headers ?? {}), text: async () => JSON.stringify(spec.body) };
};

test("Kids and locked profiles never get the section and never send a request", async () => {
  const { view, requests } = await setup({ scope: null, answer: async () => myListsResponse() });
  assert.equal(view.mdblistSectionHtml(), "");
  const host = libraryHost();
  host.innerHTML = `<section id="mdblist-lists"></section>`;
  view.mountMdblistLists(host);
  await flush();
  assert.equal(requests.length, 0);
  assert.equal(host.querySelector("#mdblist-lists").innerHTML, "");
});

test("re-rendering the Library while the lists load reuses the request and paints the new section", async () => {
  let release;
  const { view, requests } = await setup({ answer: () => new Promise((resolve) => { release = () => resolve(myListsResponse()); }) });
  const host = libraryHost();
  const first = renderLibrary(view, host);
  assert.match(first.innerHTML, /Loading your lists/);
  const second = renderLibrary(view, host);
  const third = renderLibrary(view, host);
  assert.notEqual(second, third);
  assert.equal(requests.length, 1, "one /lists/user request however often the Library renders");
  release();
  await flush();
  assert.equal(requests.length, 1);
  assert.equal(third.isConnected, true);
  assert.match(third.innerHTML, new RegExp(fixture.myLists.expected[0].name));
  assert.match(third.innerHTML, /data-mdblist-refresh/);
});

test("a first load that never answers ends with the network message and a Refresh button", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { view, requests } = await setup({ key: "KEY-STALLED", answer: () => new Promise(() => {}) });
  const host = libraryHost();
  const section = renderLibrary(view, host);
  assert.equal(requests.length, 1);
  t.mock.timers.tick(20_000);
  await flush();
  assert.ok(section.innerHTML.includes(fixture.copy.network));
  assert.match(section.innerHTML, /data-mdblist-refresh/);
});

const listReply = (spec, remaining) => {
  const headers = new Headers(spec.headers ?? {});
  if (remaining !== undefined) headers.set("X-RateLimit-Remaining", String(remaining));
  return { status: spec.status, type: "basic", headers, text: async () => JSON.stringify(spec.body) };
};

for (const [index, expectedRemaining] of [[1, 0], [7, 412], [0, null], [3, null]]) {
  const error = fixture.errors[index];
  test("a cursor " + error.expected + " stops later rows and reports the failure", async () => {
    const scope = "cursor-" + index;
    store.set(scope + ":" + fixture.shownListsKey, "[101,102]");
    const { view, requests } = await setup({ scope, answer: async (url) => {
      if (new URL(url).pathname === "/lists/user") return myListsResponse();
      return listReply(new URL(url).searchParams.has("cursor") ? error : fixture.items.pages[0]);
    } });
    const section = renderLibrary(view, libraryHost());
    await flush();
    assert.deepEqual(requests.map((url) => url.pathname), ["/lists/user", "/lists/101/items", "/lists/101/items"]);
    assert.ok(section.innerHTML.includes(fixture.copy[error.expected]));
    if (expectedRemaining !== null) {
      assert.ok(section.innerHTML.includes(expectedRemaining + " of 1000 MDBList requests left today"));
      assert.match(section.innerHTML, /tt2049403/);
    } else {
      assert.doesNotMatch(section.innerHTML, /tt2049403/);
    }
  });
}

for (const index of [4, 5, 0, 3]) {
  const error = fixture.errors[index];
  test("a first-page " + error.status + " with zero quota stops the next list and preserves authorisation errors", async () => {
    const scope = "spent-error-" + index;
    store.set(scope + ":" + fixture.shownListsKey, "[101,102]");
    const { view, requests } = await setup({ scope, answer: async (url) =>
      new URL(url).pathname === "/lists/user" ? myListsResponse() : listReply(error, 0) });
    const section = renderLibrary(view, libraryHost());
    await flush();
    assert.deepEqual(requests.map((url) => url.pathname), ["/lists/user", "/lists/101/items"]);
    const auth = error.status === 401 || error.status === 403;
    assert.ok(section.innerHTML.includes(fixture.copy[auth ? error.expected : "dailyLimit"]));
    if (!auth) assert.match(section.innerHTML, /0 of 1000 MDBList requests left today/);
  });
}

for (const atList of [false, true]) {
  test("a successful final daily request stops " + (atList ? "all rows" : "cursor paging"), async () => {
    const scope = "spent-" + atList;
    store.set(scope + ":" + fixture.shownListsKey, "[101,102]");
    const { view, requests } = await setup({ scope, answer: async (url) => {
      const lists = new URL(url).pathname === "/lists/user";
      return listReply(lists ? fixture.myLists : fixture.items.pages[0], lists === atList ? 0 : 20);
    } });
    const section = renderLibrary(view, libraryHost());
    await flush();
    assert.equal(requests.length, atList ? 1 : 2);
    assert.ok(section.innerHTML.includes(fixture.copy.dailyLimit));
    assert.equal(section.innerHTML.includes("tt2049403"), !atList);
  });
}

for (const mode of ["load", "toggle", "key", "profile"]) {
  test("cursor paging retires when the active identity changes during " + mode, async () => {
    const scope = "retire-" + mode;
    if (mode !== "toggle") store.set(scope + ":" + fixture.shownListsKey, "[101,102]");
    let release;
    const { view, requests } = await setup({ scope, answer: async (url) => {
      if (new URL(url).pathname === "/lists/user") return myListsResponse();
      if (new URL(url).searchParams.has("cursor")) return listReply(fixture.items.pages[1]);
      return new Promise((resolve) => { release = () => resolve(listReply(fixture.items.pages[0])); });
    } });
    const host = libraryHost();
    const section = renderLibrary(view, host);
    await flush();
    if (mode === "toggle") section.querySelector("[data-mdblist-list]").click();
    assert.equal(requests.length, 2);
    if (mode === "key") globalThis.mdblistView.key = "OTHER";
    else if (mode === "profile") globalThis.mdblistView.scope = "other-profile";
    else {
      globalThis.mdblistView.scope = null;
      renderLibrary(view, host);
    }
    release();
    await flush();
    assert.equal(requests.length, 2);
    assert.doesNotMatch(host.innerHTML, /tt2049403/);
  });
}

test("an old picker cannot save a selection after a key change", async () => {
  const scope = "old-picker";
  const { view, requests } = await setup({ scope, answer: async () => myListsResponse() });
  const section = renderLibrary(view, libraryHost());
  await flush();
  globalThis.mdblistView.key = "OTHER";
  section.querySelector("[data-mdblist-list]").click();
  await flush();
  assert.equal(store.has(scope + ":" + fixture.shownListsKey), false);
  assert.equal(requests.length, 1);
});

test("a detached list chip cannot select or fetch using a remounted key in the same section", async () => {
  const scope = "old-chip";
  const { view, requests } = await setup({ scope, answer: async () => myListsResponse() });
  const host = libraryHost();
  const section = renderLibrary(view, host);
  await flush();
  const old = section.querySelector("[data-mdblist-list]");
  globalThis.mdblistView.key = "OTHER";
  view.mountMdblistLists(host);
  await flush();
  old.click();
  await flush();
  assert.equal(store.has(scope + ":" + fixture.shownListsKey), false);
  assert.equal(requests.length, 2);
});

for (const index of [0, 3, 1, 7]) {
  const refusal = fixture.errors[index];
  test("a late private row cannot overrule another toggle's " + refusal.expected, async () => {
    let release;
    const { view, requests } = await setup({ scope: "concurrent-" + index, answer: async (url) => {
      const { pathname, searchParams } = new URL(url);
      if (pathname === "/lists/user") return myListsResponse();
      if (pathname === "/lists/101/items") return listReply(refusal);
      if (searchParams.has("cursor")) return listReply(fixture.items.pages[1]);
      return new Promise((resolve) => { release = () => resolve(listReply(fixture.items.pages[0])); });
    } });
    const host = libraryHost();
    const section = renderLibrary(view, host);
    await flush();
    section.querySelectorAll("[data-mdblist-list]")[1].click();
    section.querySelectorAll("[data-mdblist-list]")[0].click();
    await flush();
    assert.ok(section.innerHTML.includes(fixture.copy[refusal.expected]));
    release();
    await flush();
    const again = renderLibrary(view, host);
    assert.doesNotMatch(again.innerHTML, /tt2049403|tt7654321/);
    assert.ok(again.innerHTML.includes(fixture.copy[refusal.expected]));
    assert.deepEqual(requests.map((url) => url.pathname), ["/lists/user", "/lists/102/items", "/lists/101/items"]);
    if (refusal.expected === "dailyLimit") assert.match(again.innerHTML, /0 of 1000 MDBList requests left today/);
  });
}

for (const index of [0, 3, 1, 7]) {
  const refusal = fixture.errors[index];
  test("refresh owns its picker until the last page, including before " + refusal.expected, async () => {
    const scope = "refresh-toggle-" + index;
    const shown = scope + ":" + fixture.shownListsKey;
    store.set(shown, "[101]");
    let release;
    let refreshing = false;
    const { view, requests } = await setup({ scope, answer: async (url) => {
      const { pathname, searchParams } = new URL(url);
      if (pathname === "/lists/user") return myListsResponse();
      if (pathname === "/lists/102/items") return listReply(refusal);
      if (!refreshing || searchParams.has("cursor")) return listReply(fixture.items.pages[1]);
      return new Promise((resolve) => { release = () => resolve(listReply(fixture.items.pages[0])); });
    } });
    const section = renderLibrary(view, libraryHost());
    await flush();
    const secondChip = () => section.querySelectorAll("[data-mdblist-list]")[1];
    const before = secondChip();
    refreshing = true;
    section.querySelector("[data-mdblist-refresh]").click();
    await flush();
    const during = secondChip();
    during.click();
    await flush();
    assert.equal(requests.length, 4, "the old snapshot cannot spend a request during refresh");
    assert.equal(store.get(shown), "[101]");
    assert.ok(during.hasAttribute("disabled"));
    release();
    await flush();
    before.click();
    during.click();
    await flush();
    assert.equal(requests.length, 5, "discard callbacks from both superseded pickers");
    assert.equal(store.get(shown), "[101]");
    assert.ok(!secondChip().hasAttribute("disabled"));
    secondChip().click();
    await flush();
    assert.equal(requests.length, 6);
    assert.ok(section.innerHTML.includes(fixture.copy[refusal.expected]));
    if (refusal.status === 401 || refusal.status === 403) assert.doesNotMatch(section.innerHTML, /tt2049403|tt7654321/);
  });
}

for (const mode of ["key changed", "section detached", "button replaced"]) {
  test("a stale refresh cannot start a load when the " + mode, async () => {
    const { view, requests } = await setup({ scope: "old-refresh-" + mode, answer: async () => myListsResponse() });
    const host = libraryHost();
    const section = renderLibrary(view, host);
    await flush();
    const old = section.querySelector("[data-mdblist-refresh]");
    if (mode === "key changed") globalThis.mdblistView.key = "OTHER";
    else if (mode === "section detached") renderLibrary(view, host);
    else view.mountMdblistLists(host);
    old.click();
    await flush();
    assert.equal(requests.length, 1);
    if (mode !== "key changed") {
      host.querySelector("[data-mdblist-refresh]").click();
      await flush();
      assert.equal(requests.length, 2, "the current control still works");
    }
  });
}

test("a toggle that finishes after a re-render paints the current section", async () => {
  let release;
  const { view, requests } = await setup({ scope: "toggle-rerender", answer: async (url) => {
    if (new URL(url).pathname === "/lists/user") return myListsResponse();
    return new Promise((resolve) => { release = () => resolve(listReply(fixture.items.pages[1])); });
  } });
  const host = libraryHost();
  const first = renderLibrary(view, host);
  await flush();
  first.querySelector("[data-mdblist-list]").click();
  const current = renderLibrary(view, host);
  release();
  await flush();
  assert.equal(requests.length, 2);
  assert.match(current.innerHTML, /tt7654321/);
});

for (const failure of ["dailyLimit", "badResponse", "unavailable", "forbidden"]) {
  test("a private list refresh handles " + failure + " without replacing the last complete row", async () => {
    const scope = "snapshot-" + failure;
    const local = scope + ":" + fixture.shownListsKey;
    store.set(local, "[101]");
    let refreshing = false;
    const { view } = await setup({ scope, answer: async (url) => {
      const { pathname, searchParams } = new URL(url);
      if (pathname === "/lists/user") return myListsResponse();
      if (!refreshing) return listReply(fixture.items.pages[searchParams.has("cursor") ? 1 : 0]);
      if (failure === "dailyLimit") return listReply(fixture.items.pages[0], 0);
      if (failure === "badResponse" || !searchParams.has("cursor")) return listReply(fixture.items.pages[0]);
      return listReply(fixture.errors[failure === "forbidden" ? 3 : 4]);
    } });
    const section = renderLibrary(view, libraryHost());
    await flush();
    assert.match(section.innerHTML, /tt7654321/);
    refreshing = true;
    section.querySelector("[data-mdblist-refresh]").click();
    await flush();
    assert.ok(section.innerHTML.includes(fixture.copy[failure]));
    if (failure === "forbidden") {
      assert.doesNotMatch(section.innerHTML, /Weekend films|tt7654321|data-mdblist-list=/);
      assert.equal(store.get(local), "[]");
    } else {
      assert.match(section.innerHTML, /tt7654321/);
      assert.equal(store.get(local), "[101]");
    }
  });
}

test("a replacement key cannot auto-select rows even for an overlapping list id", async () => {
  const scope = "key-replacement";
  const local = scope + ":" + fixture.shownListsKey;
  store.set(local, "[101]");
  const { view, requests } = await setup({ scope, answer: async (url) =>
    new URL(url).pathname === "/lists/user" ? myListsResponse() : listReply(fixture.items.pages[1]) });
  const host = libraryHost();
  const section = renderLibrary(view, host);
  await flush();
  assert.match(section.innerHTML, /tt7654321/);
  globalThis.mdblistView.key = "OTHER";
  view.mountMdblistLists(host);
  await flush();
  assert.equal(requests.length, 3);
  assert.equal(store.get(local), "[]");
  assert.doesNotMatch(section.innerHTML, /tt7654321/);
});

test("hiding a row while its first page loads stops the next cursor", async () => {
  let release;
  const { view, requests } = await setup({ scope: "opt-out", answer: async (url) => {
    const { pathname, searchParams } = new URL(url);
    if (pathname === "/lists/user") return myListsResponse();
    if (searchParams.has("cursor")) return listReply(fixture.items.pages[1]);
    return new Promise((resolve) => { release = () => resolve(listReply(fixture.items.pages[0])); });
  } });
  const section = renderLibrary(view, libraryHost());
  await flush();
  section.querySelector("[data-mdblist-list]").click();
  section.querySelector("[data-mdblist-list]").click();
  release();
  await flush();
  assert.equal(requests.length, 2);
  assert.doesNotMatch(section.innerHTML, /tt7654321|tt2049403/);
});

test("a hidden row still accounts for the last allowed request", async () => {
  let release;
  const { view, requests } = await setup({ scope: "opt-out-limit", answer: async (url) => {
    const { pathname } = new URL(url);
    if (pathname === "/lists/user") return myListsResponse();
    if (pathname === "/lists/101/items") return new Promise(resolve => { release = () => resolve(listReply(fixture.items.pages[0], 0)); });
    return listReply(fixture.items.pages[1]);
  } });
  const section = renderLibrary(view, libraryHost());
  await flush();
  section.querySelector("[data-mdblist-list]").click();
  section.querySelector("[data-mdblist-list]").click();
  release();
  await flush();
  section.querySelectorAll("[data-mdblist-list]")[1].click();
  await flush();
  assert.equal(requests.length, 2);
  assert.ok(section.innerHTML.includes(fixture.copy.dailyLimit));
});

for (const refusal of [fixture.errors[0], fixture.errors[3]]) {
  test("a hidden row's " + refusal.expected + " still clears other private rows", async () => {
    let release;
    const scope = "opt-out-revoked-" + refusal.expected;
    const local = scope + ":" + fixture.shownListsKey;
    store.set(local, "[102]");
    const { view } = await setup({ scope, answer: async (url) => {
      const { pathname } = new URL(url);
      if (pathname === "/lists/user") return myListsResponse();
      if (pathname === "/lists/101/items") return new Promise(resolve => { release = () => resolve(listReply(refusal)); });
      return listReply(fixture.items.pages[1]);
    } });
    const section = renderLibrary(view, libraryHost());
    await flush();
    assert.match(section.innerHTML, /tt7654321/);
    section.querySelector("[data-mdblist-list]").click();
    section.querySelector("[data-mdblist-list]").click();
    release();
    await flush();
    assert.doesNotMatch(section.innerHTML, /Weekend films|tt7654321|data-mdblist-list=/);
    assert.equal(store.get(local), "[]");
  });
}
