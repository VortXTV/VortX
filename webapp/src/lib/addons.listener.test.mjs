import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const { Storage, session, seedOwned, storageEvent } = await import("./auth-adoption.fixtures.mjs");
const tab = new Storage();
globalThis.sessionStorage = tab;
const values = new Map();
globalThis.localStorage = {
  getItem: (key) => (values.has(key) ? values.get(key) : null),
  setItem: (key, value) => values.set(key, String(value)),
  removeItem: (key) => values.delete(key),
  clear: () => values.clear(),
};

const { renderAddons, wireAddons } = await import("../views/addons.ts");
const { blockNativeAccountProjection, setNativeAccountProjection } = await import("./store.ts");

test("persistent add-ons host receives one delegated click listener across renders", () => {
  let clickBindings = 0;
  let submitBindings = 0;
  const host = {
    querySelector(selector) {
      if (selector !== "#addon-form") return null;
      return {
        addEventListener(type) {
          if (type === "submit") submitBindings += 1;
        },
      };
    },
    addEventListener(type) {
      if (type === "click") clickBindings += 1;
    },
  };

  wireAddons(host);
  wireAddons(host);
  wireAddons(host);

  assert.equal(submitBindings, 3, "each newly rendered form still needs its own submit listener");
  assert.equal(clickBindings, 1, "the persistent main host must not accumulate delegated click listeners");
});

test("account recovery gives the Add-ons form an actionable refusal and keeps its draft", async () => {
  let markup = "", elements, submit;
  const host = {
    get innerHTML() { return markup; },
    set innerHTML(html) {
      markup = html;
      const button = { disabled: html.includes('type="submit" disabled') };
      elements = {
        "#addon-form": {
          addEventListener(_type, handler) { submit = handler; },
          querySelector() { return button; },
        },
        "#addon-url": { value: "" },
        "#addon-error": { hidden: true, textContent: "" },
      };
    },
    querySelector(selector) { return elements?.[selector] ?? null; },
    querySelectorAll() { return []; },
    addEventListener() {},
  };
  const url = "https://private-addon.test/configured-secret/manifest.json";
  let fetches = 0, changes = 0;
  globalThis.fetch = async () => { fetches++; return Response.json({ id: "sample", name: "Sample" }); };
  try {
    renderAddons(host, [], () => { changes++; });
    wireAddons(host);
    elements["#addon-url"].value = url;
    blockNativeAccountProjection("account.example");
    await submit({ preventDefault() {} });
    assert.match(elements["#addon-error"].textContent, /Sync now/);
    assert.doesNotMatch(elements["#addon-error"].textContent, /configured-secret|invalid manifest/i);
    assert.equal(elements["#addon-error"].hidden, false);
    assert.equal(elements["#addon-url"].value, url);
    renderAddons(host, [{ transportUrl: url, manifest: { id: "sample", name: "Sample" } }], () => { changes++; });
    assert.match(host.innerHTML, /type="submit" disabled/);
    assert.doesNotMatch(host.innerHTML, /configured-secret/);
    assert.equal(elements["#addon-url"].value, url);
    assert.equal(fetches, 0);
    assert.equal(changes, 0);
  } finally {
    setNativeAccountProjection(null);
  }
});

const { createFakeDom, FakeEvent } = await import("./fixtures/fakeDom.mjs");
const { installedUrls, loadInstalledAddons, registerAddonsSyncPusher } = await import("./store.ts");
const { activeProfileId } = await import("./profiles.ts");
const collection = "https://api.strem.io/addonscollection.json";
const transportUrl = "https://films.example.org/manifest.json";
const listing = { transportUrl, manifest: {
  id: "public", name: "Films <em>for all</em>", description: '<img src="https://images.example.org/tracker">',
  logo: "https://images.example.org/never", types: ["movie"],
} };
const installed = "vortx.web.addons.v1";
const turn = () => new Promise(resolve => setImmediate(resolve));
const find = (root, action) => root.querySelector('[data-directory="' + action + '"]');
const click = (root, action) => {
  const button = find(root, action);
  assert.ok(button, "directory control " + action);
  button.click();
  return button;
};

function directory(t, respond) {
  globalThis.HTMLElement = class {};
  const { document } = createFakeDom({ Base: HTMLElement });
  globalThis.document = document;
  t.after(() => { delete globalThis.document; });
  const host = document.createElement("main");
  document.body.appendChild(host);
  const calls = [], pushes = [];
  let changes = 0;
  registerAddonsSyncPusher(edit => pushes.push(edit));
  const render = (addons = []) => { renderAddons(host, addons, () => { changes++; }); wireAddons(host); };
  globalThis.fetch = async (url, init) => {
    calls.push({ url, init });
    return respond(url, calls.length);
  };
  t.after(() => {
    registerAddonsSyncPusher(null);
    setNativeAccountProjection(null);
    values.delete(installed);
    delete globalThis.fetch;
  });
  render();
  return { host, render, calls, pushes, changes: () => changes };
}

test("names in the directory, review and installed controls are text while installation keeps its exact URL", async t => {
  const manifest = { ...listing.manifest, name: "Caf&eacute; &amp;amp; Film",
    description: "One&lt;br&gt;Two &#60;script&#62; \u202eOK", logo: undefined };
  const { host, calls, render } = directory(t, url => Response.json(url === collection
    ? [{ transportUrl, manifest }] : manifest));
  click(host, "load");
  await turn();
  const section = host.querySelector("#community-addons");
  assert.match(section.textContent, /Café & Film/);
  assert.match(section.textContent, /One\nTwo <script> +OK/);
  assert.equal(section.querySelector("script"), null);
  const search = section.querySelector('input[type="search"]');
  for (const term of ["Caf&eacute;", "Café & Film"]) {
    search.value = term;
    search.dispatchEvent(new FakeEvent("input", { bubbles: true }));
    assert.equal(find(section, "review").getAttribute("aria-label"), "Review Café & Film");
  }
  click(section, "review");
  assert.match(section.textContent, /Café & Film/);
  click(section, "install");
  await turn();
  assert.deepEqual(calls.map(row => row.url), [collection, transportUrl]);
  render([{ transportUrl, manifest }]);
  const card = host.querySelector('[data-action="remove-addon"]').closest(".addon-card");
  assert.match(card.textContent, /Café & Film/);
  assert.equal(card.querySelector("button").getAttribute("aria-label"), "Remove Café & Film");
  assert.equal(card.querySelector("script"), null);
  assert.equal(card.textContent.includes("\u202e"), false);
  assert.equal(manifest.name, "Caf&eacute; &amp;amp; Film");
});

test("community browsing discloses the recipient before any request, filters locally and requires review then Install", async t => {
  const other = { transportUrl: "https://audio.example.org/manifest.json", manifest: { id: "audio", name: "Audio" } };
  const { host, calls, changes, pushes } = directory(t, url => Response.json(url === collection
    ? [listing, other, { ...listing, transportUrl: transportUrl.replace("films", "FILMS") }]
    : { id: "public", name: "Real manifest", types: ["movie"] }));
  const draft = host.querySelector("#addon-url");
  draft.value = "https://manual.example.org/personal/manifest.json";
  const section = host.querySelector("#community-addons");
  assert.ok(section, "optional directory is mounted");
  assert.match(section.textContent, /api\.strem\.io/);
  assert.match(section.textContent, /IP address/);
  assert.equal(calls.length, 0);
  click(host, "load");
  await turn();
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, collection);
  assert.equal(section.querySelectorAll('[data-directory="review"]').length, 2, "duplicate addresses collapse");
  assert.ok(section.textContent.includes("Films <em>for all</em>"));
  assert.equal(section.querySelector("img, a, em"), null);
  assert.ok(!section.innerHTML.includes(listing.manifest.logo));
  assert.ok(!section.innerHTML.includes(transportUrl));
  const search = section.querySelector('input[type="search"]');
  search.value = "films";
  search.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.equal(section.querySelectorAll('[data-directory="review"]').length, 1);
  assert.equal(find(section, "install"), null);
  click(host, "review");
  assert.match(section.textContent, /films\.example\.org/);
  assert.match(section.textContent, /searches|titles/);
  assert.equal(calls.length, 1);
  assert.equal(values.has(installed), false);
  assert.equal(changes(), 0);
  assert.equal(pushes.length, 0);
  const confirm = click(host, "install");
  confirm.click();
  await turn();
  assert.deepEqual(calls.map(call => call.url), [collection, transportUrl]);
  for (const { init } of calls) {
    assert.equal(init.credentials, "omit");
    assert.equal(init.referrerPolicy, "no-referrer");
    assert.equal(init.redirect, "error");
    assert.equal(init.cache, "no-store");
    assert.ok(init.signal);
  }
  assert.ok(installedUrls().includes(transportUrl));
  assert.equal(changes(), 1);
  assert.equal(pushes.length, 1);
  assert.equal(pushes[0].descriptor.manifest.name, "Real manifest");
  assert.equal(draft.value, "https://manual.example.org/personal/manifest.json");
});

test("the directory refuses unsafe addresses, untrusted redirects, malformed or oversized collections and permits retry", async t => {
  const bad = ["http://films.example.org", "https://localhost", "https://printer.local", "https://dev.internal",
    "https://127.1", "https://169.254.169.254", "https://[::1]", "https://10.0.0.1", "https://192.168.1.1",
    "https://who:secret@films.example.org", "https://films.example.org:9999", "https://films.example.org/#bad",
    "https://films.example.org/?key=secret", "https://films.example.org/%2e%2e", "https://other.example.org\\@films.example.org"];
  const responses = [
    new Response(null, { status: 503 }), new Response("not JSON"), Response.json({ addons: [listing] }),
    Object.assign(Object.create(null), { ok: true, redirected: true, body: Response.json([listing]).body }),
    new Response(JSON.stringify([listing]), { headers: { "Content-Length": "9000000" } }),
    new Response(JSON.stringify([listing]) + " ".repeat(4 * 1024 * 1024)),
    Response.json([null, {}, ...bad.map(url => ({ ...listing, transportUrl: url + "/manifest.json" }))]),
    Response.json([listing]),
  ];
  const { host, calls } = directory(t, () => responses.shift());
  while (responses.length > 1) {
    click(host, "load");
    await turn();
    assert.equal(find(host, "review"), null);
    assert.match(host.querySelector("#community-addons").textContent, /unavailable|couldn.t load|try again/i);
  }
  click(host, "load");
  await turn();
  assert.ok(find(host, "review"));
  assert.ok(calls.every(call => call.url === collection));
});

test("a rejected, mismatched or oversized manifest never installs, even after a listing was reviewed", async t => {
  const { host, calls, pushes, changes } = directory(t, (_, n) => [
    () => Response.json([listing]),
    () => Response.json({ id: "public", name: "Bad", resources: {} }),
    () => Response.json({ id: "different", name: "Another provider" }),
    () => new Response(JSON.stringify(listing.manifest) + " ".repeat(1024 * 1024)),
  ][n - 1]());
  click(host, "load");
  await turn();
  click(host, "review");
  for (let i = 0; i < 3; i++) {
    click(host, "install");
    await turn();
    assert.equal(calls.at(-1).url, transportUrl);
    assert.match(host.querySelector("#community-addons").textContent, /couldn.t install|could not install/i);
    assert.equal(values.has(installed), false);
    assert.equal(pushes.length, 0);
    assert.equal(changes(), 0);
  }
  assert.equal(calls.length, 4);
});

test("close and rerender retire directory requests and late installs without disturbing manual entry", async t => {
  const first = Promise.withResolvers(), manifest = Promise.withResolvers();
  const { host, calls, changes, pushes, render } = directory(t, (_, n) =>
    n === 1 ? first.promise : n === 2 ? Response.json([listing]) : manifest.promise);
  click(host, "load");
  click(host, "close");
  assert.equal(calls[0].init.signal.aborted, true);
  click(host, "load");
  await turn();
  first.resolve(Response.json([{ ...listing, manifest: { ...listing.manifest, name: "Stale entry" } }]));
  await turn();
  assert.doesNotMatch(host.textContent, /Stale entry/);
  const input = host.querySelector('input[type="search"]');
  input.value = "films";
  input.dispatchEvent(new FakeEvent("input", { bubbles: true }));
  assert.ok(find(host, "review"), "a retired response cannot replace the list used by a new search");
  click(host, "review");
  click(host, "install");
  render();
  assert.equal(calls[2].init.signal.aborted, true);
  manifest.resolve(Response.json(listing.manifest));
  await turn();
  assert.equal(values.has(installed), false);
  assert.equal(pushes.length, 0);
  assert.equal(changes(), 0);
});

test("a stale local profile id must not silently turn into a guest owner approval", async t => {
  const { host, calls } = directory(t, () => Response.json([listing]));
  const key = "vortx.web.activeProfile.v1";
  values.set(key, "removed-profile");
  try {
    click(host, "load");
    await turn();
    assert.equal(calls.length, 0);
  } finally { values.delete(key); }
});

test("real Add-ons route reuses the reviewed response without fetching its manifest or artwork again", async t => {
  const manual = "https://existing.example.org/manifest.json";
  values.set(installed, JSON.stringify([manual]));
  let communityRequests = 0;
  const { host, calls } = directory(t, url => {
    if (url === collection) return Response.json([listing]);
    if (url !== transportUrl) return Response.json({ id: "existing", name: "Already installed" });
    if (++communityRequests > 1) return Response.json({ id: "changed", name: "Unexpected replacement" });
    return Response.json({ id: "public", name: "Checked listing", logo: "https://logos.example.org/contact" });
  });
  const main = readFileSync(new URL("../main.ts", import.meta.url), "utf8");
  const routes = main.slice(main.indexOf("async function renderRoute("), main.indexOf("/** Wire the search box:"));
  const none = () => {};
  const deps = { disposeLogin: none, disposeApprove: none, disposeFeatured: none, disposeSearch: none, disposeDiscover: none, disposeLibrary: none, disposeSettingsHistory: none, isPlayerOpen: () => false,
    markActiveNav: none, pageTitle: none, document: {}, setDetailVisible: none, mainHost: () => host,
    parseRoute: () => ({ name: "addons" }), renderAddons, wireAddons, loadInstalledAddons };
  const state = main.slice(main.indexOf("let addons: Addon[]"), main.indexOf("const APP_SHELL ="));
  const take = t.mock.fn(() => undefined);
  const entry = Function(...Object.keys(deps),
    stripTypeScriptTypes(state + routes, { mode: "strip" }) +
    ";return {renderRoute, read: () => addons, bind: lookup => { focusLookup = lookup; }};")(...Object.values(deps));
  entry.bind({ take });
  await entry.renderRoute(deps.parseRoute());
  assert.deepEqual(take.mock.calls[0].arguments, [{ name: "addons" }]);
  click(host, "load"); await turn(); click(host, "review"); click(host, "install");
  await turn();
  assert.equal(communityRequests, 1, "reload and automatic health must use the admitted manifest");
  assert.equal(entry.read().find(a => a.transportUrl === transportUrl)?.manifest.id, "public");
  assert.match(host.textContent, /Checked listing/);
  assert.doesNotMatch(host.innerHTML, /logos\.example\.org|Unexpected replacement/);
  assert.equal(calls.filter(call => call.url === manual).length, 2, "manual add-ons still load and receive their health check");
});

test("a public route distinguishes same-host entries through review without exposing a configured path", async t => {
  const rows = ["films", "series", "user-secret/opaque-ID-012345678901234567890"].map(path => ({
    ...listing, transportUrl: "https://shared.example.org/" + path + "/manifest.json",
  }));
  const { host, calls } = directory(t, () => Response.json(rows));
  click(host, "load"); await turn();
  const section = host.querySelector("#community-addons");
  assert.match(section.textContent, /shared\.example\.org\/films\/manifest\.json/);
  assert.match(section.textContent, /shared\.example\.org\/series\/manifest\.json/);
  assert.doesNotMatch(section.innerHTML, /user-secret|opaque-ID/);
  section.querySelectorAll('[data-directory="review"]')[1].click();
  assert.match(section.textContent, /shared\.example\.org\/series\/manifest\.json/);
  assert.doesNotMatch(section.textContent, /shared\.example\.org\/films/);
  assert.equal(calls.length, 1);
});

test("a failed guest save cannot announce an installation or request a reload", async t => {
  const { host, changes, pushes } = directory(t, url => Response.json(url === collection ? [listing] : listing.manifest));
  const set = localStorage.setItem;
  localStorage.setItem = (k, v) => { if (k === installed) throw new Error("quota"); set(k, v); };
  try {
    click(host, "load"); await turn(); click(host, "review"); click(host, "install"); await turn();
    assert.equal(changes(), 0);
    assert.equal(pushes.length, 0);
    assert.equal(values.has(installed), false);
    assert.match(host.textContent, /couldn.t install|could not install/i);
  } finally { localStorage.setItem = set; }
});

test("hosted playlists keep management links out of markup and retain exact health and removal targets", async t => {
  const hosted = slug => "https://iptv.vortx.tv/c/" + slug + "/manifest.json";
  const rows = ["SyntheticFeed_A", "SyntheticFeed_B"].map((slug, i) => ({
    manifest: { id: "live", name: "Channels " + i, types: ["tv"], behaviorHints: { configurable: true } },
    transportUrl: hosted(slug),
  }));
  values.set(installed, JSON.stringify(rows.map(row => row.transportUrl)));
  const { host, render, calls, changes } = directory(t, () => new Response("ok"));
  render(rows);
  await turn();
  assert.doesNotMatch(host.innerHTML, /SyntheticFeed_|the key lives inside.*never in/i);
  assert.deepEqual(calls.map(c => c.url), rows.map(row => row.transportUrl));
  assert.deepEqual([...host.querySelectorAll("[data-health-url]")].map(node => node.textContent), ["Online", "Online"]);
  const buttons = host.querySelectorAll('[data-action="remove-addon"]');
  assert.equal(buttons.length, 2);
  buttons[1].click();
  assert.equal(changes(), 1);
  assert.ok(installedUrls().includes(hosted("SyntheticFeed_A")));
  assert.ok(!installedUrls().includes(hosted("SyntheticFeed_B")));
});

function healthView(t, count, respond) {
  const rows = Array.from({ length: count }, (_, i) => ({
    transportUrl: `https://addon${i}.example.org/manifest.json`,
    manifest: { id: String(i), name: "Example " + i },
  }));
  values.set(installed, JSON.stringify(rows.map(row => row.transportUrl)));
  const view = directory(t, respond);
  view.render(rows);
  return { ...view, rows, badges: () => [...view.host.querySelectorAll("[data-health-url]")],
    recheck: () => view.host.querySelector('[data-action="recheck-health"]').click() };
}

function heldBody(t) {
  let sink, cancelled = false;
  const response = new Response(new ReadableStream({
    start(controller) { sink = controller; },
    cancel() { cancelled = true; },
  }));
  const finish = () => {
    if (!cancelled && sink) { sink.enqueue(new Uint8Array([1])); sink.close(); sink = null; }
  };
  t.after(finish);
  return { response, finish, cancelled: () => cancelled };
}

test("health checks admit four full reads at a time and start the next as soon as a slot frees", async t => {
  const bodies = Array.from({ length: 10 }, () => heldBody(t));
  const { calls, badges } = healthView(t, 10, (_, n) => bodies[n - 1].response);
  await turn();
  assert.equal(calls.length, 4);
  bodies[2].finish(); await turn();
  assert.equal(calls.length, 5);
  assert.equal(badges()[2].textContent, "Online");
  assert.equal(badges()[4].textContent, "Checking…");
  for (const body of bodies) body.finish();
  await turn();
  assert.equal(calls.length, 10);
  assert.ok(badges().every(b => b.textContent === "Online"));
});

test("health reads count bytes without decoding, reject excessive lengths and release oversized or invalid streams", async t => {
  const cap = 2 * 1024 * 1024;
  let decoded = 0;
  const replies = [];
  function streamed(chunks, headers = {}, status = 200) {
    const read = { pulls: 0, cancelled: false };
    const body = new ReadableStream({
      pull(c) {
        const chunk = chunks[read.pulls++];
        if (chunk) c.enqueue(chunk); else c.close();
      },
      cancel() { read.cancelled = true; },
    }, { highWaterMark: 0 });
    const response = new Response(body, { headers, status });
    for (const method of ["text", "json", "arrayBuffer", "blob"]) response[method] = async () => { decoded++; };
    replies.push(response);
    return read;
  }
  const page = new Uint8Array(16384).fill(255);
  const full = streamed(Array(128).fill(page));
  const declared = streamed([page], { "content-length": String(cap + 1) });
  const overflow = streamed([new Uint8Array(cap), new Uint8Array([42]), page], { "content-length": "1" });
  const invalid = streamed(["not a byte chunk"]);
  const refused = streamed([page], {}, 429);
  const { badges } = healthView(t, replies.length, (_, n) => replies[n - 1]);
  await turn();
  assert.equal(decoded, 0);
  assert.deepEqual(full, { pulls: 129, cancelled: false });
  assert.deepEqual(declared, { pulls: 0, cancelled: true });
  assert.deepEqual(overflow, { pulls: 2, cancelled: true });
  assert.ok(invalid.cancelled && refused.cancelled);
  assert.deepEqual(badges().map(b => b.textContent), ["Online", "Too large", "Too large", "Unreachable", "Unreachable"]);
});

test("repeated rechecks retire previous reads and late replies cannot paint the latest badges", async t => {
  const old = heldBody(t), delayed = Promise.withResolvers();
  const { calls, badges, recheck } = healthView(t, 1, (_, n) =>
    n === 1 ? old.response : n === 2 ? delayed.promise : new Response(null, { status: 503 }));
  await turn();
  recheck(); recheck();
  delayed.resolve(Response.json({}));
  await turn();
  old.finish(); await turn();
  assert.ok(old.cancelled());
  assert.deepEqual(calls.map(c => c.init.signal.aborted), [true, true, false]);
  assert.equal(badges()[0].textContent, "Unreachable");
});

test("inherited and default health rows work read-only without serialising unchanged manifests", async t => {
  const { setNativeProfiles } = await import("./profiles.ts");
  const { captureAddonRemoval } = await import("./store.ts");
  const { CINEMETA_URL } = await import("./addon.ts");
  const id = activeProfileId(), scope = "account.example";
  const entry = { identity: "films", addon: structuredClone(listing) };
  const project = (record, binding = "shared") => {
    const ownerAddons = [record];
    setNativeProfiles(scope, [{ id, name: "Viewer", binding, look: {}, restricted: false }]);
    setNativeAccountProjection({
      scope, profiles: [{ id, binding, main: false, settings: { disabledAddons: [] } }], ownerAddons,
      addonsByProfile: { [id]: ownerAddons }, addonOrderByProfile: { [id]: [record.identity] },
    });
  };
  project(entry);
  t.after(() => setNativeProfiles("", null));
  const { calls, host, render } = directory(t, () => Response.json({}));
  const stringify = JSON.stringify;
  let copies = 0;
  t.mock.method(JSON, "stringify", (value, ...args) => {
    if (value === entry) copies++;
    return stringify(value, ...args);
  });
  render([entry.addon, { transportUrl: CINEMETA_URL, manifest: { id: "default", name: "Default" } }]);
  await turn();
  assert.deepEqual(calls.map(c => c.url), [transportUrl, CINEMETA_URL]);
  assert.equal(host.querySelector('[data-action="remove-addon"]'), null);
  assert.deepEqual([...host.querySelectorAll("[data-health-url]")].map(b => b.textContent), ["Online", "Online"]);
  assert.equal(copies, 0);

  const current = captureAddonRemoval();
  project(structuredClone(entry));
  assert.equal(current(transportUrl), true);
  const changed = structuredClone(entry);
  changed.addon.manifest.name = "Other";
  project(changed);
  assert.equal(current(transportUrl), false);
  project(entry, "replacement");
  assert.equal(current(transportUrl), false);
  project(entry);
  entry.addon.transportUrl = "https://changed.example.org/manifest.json";
  assert.equal(current(transportUrl), false, "an in-place URL edit retires the previous address");
});

test("changing a profile binding while retaining the same profile ID stops its health check", async t => {
  const { setNativeProfiles } = await import("./profiles.ts");
  const id = activeProfileId();
  const scope = "account.example";
  globalThis.window = new EventTarget();
  t.after(() => { setNativeProfiles("", null); delete globalThis.window; });
  function project(binding) {
    setNativeProfiles(scope, [{ id, name: "Viewer", binding, look: {}, restricted: false }]);
    setNativeAccountProjection({
      scope, profiles: [{ id, binding, main: true, settings: { disabledAddons: [] } }],
      addonsByProfile: { [id]: [{ identity: "films", addon: listing }] }, addonOrderByProfile: { [id]: ["films"] },
    });
  }
  project("first");
  const body = heldBody(t);
  const { host, calls, render } = directory(t, () => body.response);
  render([listing]);
  await turn();
  assert.equal(calls.length, 1);
  project("second");
  await turn();
  assert.ok(calls[0].init.signal.aborted && body.cancelled());
  assert.equal(host.querySelector("[data-health-url]").textContent, "Checking…");
});

test("switching a mounted Add-ons view to a blocked profile cancels pending bodies and skips the queue", async t => {
  globalThis.window = new EventTarget();
  t.after(() => { delete globalThis.window; });
  const bodies = Array.from({ length: 6 }, () => heldBody(t));
  const { calls, badges } = healthView(t, 6, (_, n) => bodies[n - 1].response);
  await turn();
  blockNativeAccountProjection("account.example");
  await turn();
  assert.ok(calls.every(c => c.init.signal.aborted));
  assert.equal(calls.length, 4);
  assert.ok(bodies.slice(0, 4).every(body => body.cancelled()));
  assert.ok(badges().every(b => b.textContent === "Checking…"));
});

test("an old badge cannot publish after a route change, detach or replacement", async t => {
  globalThis.window = new EventTarget();
  t.after(() => { delete globalThis.window; });
  const bodies = Array.from({ length: 3 }, () => heldBody(t));
  const { host, calls, render, rows, badges } = healthView(t, 1, (_, n) => bodies[n - 1].response);
  const first = badges()[0]; await turn();
  render(rows);
  const second = badges()[0]; await turn();
  window.dispatchEvent(new Event("hashchange"));
  render(rows);
  const third = badges()[0]; await turn();
  host.remove();
  for (const body of bodies) body.finish();
  await turn();
  assert.ok(calls[0].init.signal.aborted && calls[1].init.signal.aborted);
  assert.ok([first, second, third].every(b => b.textContent === "Checking…"));
});

test("slow timing includes the complete body, and a timed-out stream frees its place", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let now = 0;
  t.mock.method(performance, "now", () => now);
  const bodies = Array.from({ length: 4 }, () => heldBody(t));
  const { calls, badges } = healthView(t, 6, (_, n) => bodies[n - 1]?.response ?? Response.json({}));
  await turn();
  now = 2501;
  t.mock.timers.tick(2501);
  bodies[0].finish(); await turn();
  assert.equal(badges()[0].textContent, "Slow");
  assert.equal(badges()[0].title, "Responded in 2501 ms");
  now = 6000;
  bodies[1].finish(); await turn();
  t.mock.timers.tick(3499);
  await turn();
  assert.equal(calls.length, 6);
  assert.ok(bodies[2].cancelled());
  assert.deepEqual(badges().map(b => b.textContent), ["Slow", "Unreachable", "Unreachable", "Unreachable", "Online", "Online"]);
});

test("disabled and installed rows stay unavailable and a rebound or restricted viewer cannot use the old listing", async t => {
  const id = activeProfileId();
  const { setNativeProfiles } = await import("./profiles.ts");
  const { startSessionAuthority, sessionOwner } = await import("./vault.ts");
  globalThis.window = new EventTarget();
  startSessionAuthority();
  const { host, render, calls } = directory(t, () => Response.json([listing]));
  values.set(installed, JSON.stringify([transportUrl]));
  render(); click(host, "load"); await turn();
  assert.equal(find(host, "review"), null);
  values.delete(installed);
  seedOwned(session("fixture"), { local: values, tab: tab.values });
  storageEvent();
  assert.equal(sessionOwner().mode, "persisted");
  t.after(() => { setNativeProfiles("", null); delete globalThis.window; });
  const project = (binding, changes = {}) => {
    const scope = "account.fixture";
    setNativeProfiles(scope, [{ id, name: "Viewer", binding, look: {}, restricted: false }]);
    setNativeAccountProjection({
      scope, profiles: [{ id, binding, main: true, settings: { disabledAddons: [] }, ...changes }],
      addonsByProfile: { [id]: [] }, addonOrderByProfile: { [id]: [] },
    });
  };
  for (const flags of [{ locked: true }, { kids: true }, { pending: true }]) {
    project("one", flags); render();
    assert.equal(find(host, "load"), null);
  }
  project("one", { settings: { disabledAddons: [transportUrl] } });
  render(); click(host, "load"); await turn();
  assert.equal(find(host, "review"), null);
  project("one");
  render(); click(host, "load"); await turn(); click(host, "review");
  const old = host.querySelector("#addon-form");
  host.querySelector("#addon-url").value = "https://manual.example.org/personal/manifest.json";
  project("two");
  click(host, "install");
  old.dispatchEvent(new FakeEvent("submit", { bubbles: true }));
  await turn();
  assert.equal(calls.length, 3, "a rebound profile cannot submit either old form");
  render();
  assert.ok(!host.querySelector("#addon-url").value, "a personal draft cannot follow a rebound profile");
  host.querySelector("#addon-url").value = "https://manual.example.org/private/manifest.json";
  project("two", { kids: true }); render();
  assert.ok(!host.querySelector("#addon-url").value, "a restricted profile cannot receive the previous draft");
  project("two"); render(); click(host, "load"); await turn(); click(host, "review");
  values.delete("vortx.session.v1");
  click(host, "install");
  assert.equal(calls.length, 4, "missing account authority prevents the request before a storage event");
  assert.ok(calls.every(call => call.url === collection));
});
