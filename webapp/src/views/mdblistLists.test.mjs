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
  assert.match(section.innerHTML, new RegExp(fixture.copy.network.replace(/[.]/g, "\\.")));
  assert.match(section.innerHTML, /data-mdblist-refresh/);
});
