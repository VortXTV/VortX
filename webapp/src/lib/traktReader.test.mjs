import { test, afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { setMaxListeners } from "node:events";
import { Storage, deferred } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, keydown } from "./fixtures/fakeDom.mjs";

// Use the real Detail renderer, public reader, vault admission, TV remote and controller.
const fixture = globalThis.traktFixture = {};
const mocks = {
  "../lib/addon": `export const fetchMeta=async()=>globalThis.traktFixture.meta, fetchSimilar=async()=>[],
    fetchSubtitles=async()=>[], fetchStreams=async()=>[];`,
  "../lib/trailer": "export const resolveBackendTrailer=async()=>globalThis.traktFixture.trailer, userTrailerLang=()=>'en';",
  "./board": "export const posterCard=()=>'';",
};
registerHooks({ resolve(specifier, context, next) {
  const code = context.parentURL?.endsWith("/views/detail.ts") && mocks[specifier];
  return code ? { url: "data:text/javascript," + encodeURIComponent(code), shortCircuit: true } : next(specifier, context);
} });
globalThis.HTMLElement = class extends EventTarget {};
const dom = createFakeDom({ Base: HTMLElement });
globalThis.document = dom.document;
document.querySelector = selector => document.documentElement.querySelector(selector);
document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
globalThis.window = Object.assign(new EventTarget(), { webOS: {}, setTimeout, clearTimeout });
setMaxListeners(32, window);
globalThis.getComputedStyle = () => ({ visibility: "visible" });
globalThis.MutationObserver = class { observe() {} };
globalThis.requestAnimationFrame = () => 0;
globalThis.location = { hash: "#/", href: "https://web.vortx.tv/", origin: "https://web.vortx.tv" };
globalThis.history = { pushState(state) { this.state = state; }, back() { this.state = null; } };
globalThis.localStorage = new Storage();
globalThis.sessionStorage = new Storage();
const roster = "vortx.web.profiles.v1";
const viewer = { id: "adult", name: "Reader", look: {} };
localStorage.setItem(roster, JSON.stringify([viewer]));
localStorage.setItem("vortx.web.activeProfile.v1", viewer.id);
const vault = await import("./vault.ts");
vault.startSessionAuthority();
const { openDetail, handleDetailClick, closeDetail } = await import("../views/detail.ts");
const { activeProfile } = await import("./profiles.ts");
const { initTvPlatform, controllerNavigate } = await import("./tvnav.ts");
const host = document.createElement("div");
host.id = "detail-host";
host.className = "active";
document.body.appendChild(host);
initTvPlatform();
const id = "tt1234567";
const movie = { id, type: "movie", name: "Lighthouse" };
const ep = { id: id + ":1:2", season: 1, episode: 2, title: "Harbour" };
const series = { ...movie, type: "series", videos: [ep] };
const client = "b".repeat(64);
const row = { id: 42, user: { username: "<svg onload=alert(1)>" }, likes: 5, spoiler: false, review: false,
  comment: "Plot [SpOiLeR] ending [/spoiler] <img src=x> ![poster](https://example.invalid/) <a href='bad'>link</a>" };
const answer = () => Response.json([row], { headers: { "X-Pagination-Page-Count": "3" } });
let reply = answer;
const requests = [];
globalThis.fetch = async (url, options) => { requests.push({ url, options }); return reply(); };
const tick = () => new Promise(resolve => setImmediate(resolve));
const action = name => host.querySelector('[data-action="' + name + '"]');
const reader = () => document.getElementById("trakt-reader");
const find = selector => reader()?.querySelector(selector);
const button = () => action("trakt-comments");
const press = async node => {
  assert.ok(node, "Detail control is available");
  node.focus();
  await handleDetailClick(node);
  await tick();
};
async function open(meta = movie, route = meta, live) {
  fixture.meta = meta;
  location.hash = "#/detail/" + route.type + "/" + route.id;
  location.href = location.origin + "/" + location.hash;
  await openDetail(host, [], route.type, route.id, null, live);
  await tick();
}
async function load(key = client) {
  const input = find("input");
  assert.ok(input, "asks only for a public application ID");
  input.value = key;
  find("[data-trakt-load]").click();
  await tick();
}
afterEach(() => {
  closeDetail();
  window.dispatchEvent(new Event("pagehide"));
  delete activeProfile().kids;
  delete activeProfile().restricted;
  localStorage.setItem(roster, JSON.stringify([viewer]));
  reply = answer;
  requests.length = 0;
  fixture.trailer = undefined;
  document.activeElement = document.body;
});

test("ordinary Detail never contacts Trakt. Offer only an exact movie, show or unambiguous episode", async () => {
  await open();
  assert.ok(button());
  await open(series);
  assert.ok(button());
  await press(action("open-episode"));
  assert.ok(button());
  for (const meta of [{ ...movie, id: "tmdb:12" }, { ...movie, id: "tt0000000" }, { ...movie, type: "tv" },
    { ...movie, behaviorHints: { isLive: true } }]) {
    await open(meta);
    assert.equal(button(), null);
  }
  await open({ ...movie, id: "tt1234568" }, movie);
  assert.equal(button(), null);
  await open(movie, movie, {});
  assert.equal(button(), null);
  for (const video of [{ ...ep, id: "opaque" }, { ...ep, parentId: "tt1234568" }, { ...ep, scheduled: true }]) {
    await open({ ...series, videos: [video] });
    await press(action("open-episode"));
    assert.equal(button(), null);
  }
  assert.equal(requests.length, 0);
});

test("no private, kids or stale Detail control can open a reader", async () => {
  await open();
  const stale = button();
  assert.ok(stale);
  await open(series);
  await press(stale);
  assert.equal(reader(), null);
  await open();
  await press(action("private-playback"));
  assert.ok(!button() || button().disabled || button().hidden);
  if (button()) await press(button());
  assert.equal(reader(), null);
  await press(action("private-playback"));
  assert.ok(button() && !button().disabled && !button().hidden);
  activeProfile().kids = true;
  await open();
  assert.equal(button(), null);
  assert.equal(requests.length, 0);
});

test("Trakt identifies its read-only role before a viewer chooses to share a movie or episode ID", async () => {
  for (const item of [movie, series]) {
    await open(item);
    if (item === series) await press(action("open-episode"));
    assert.match(button().textContent, /Trakt comments.*read.only/i);
    await press(button());
    assert.match(reader().textContent, /doesn’t link.*account/i);
    assert.match(reader().textContent, /scrobbl/i);
    assert.equal(requests.length, 0);
    find("[data-trakt-close]").click();
  }
});

test("public ID needs a deliberate submission, never persists or appears in markup, and can be forgotten", async () => {
  await open();
  const before = [localStorage.writes.length, sessionStorage.writes.length];
  await press(button());
  assert.equal(reader().getAttribute("aria-modal"), "true");
  assert.equal(requests.length, 0);
  await load("Bearer " + client);
  assert.equal(requests.length, 0);
  assert.match(reader().textContent, /client ID/i);
  await load();
  assert.equal(requests.length, 1);
  assert.ok(!reader().innerHTML.includes(client));
  assert.deepEqual([localStorage.writes.length, sessionStorage.writes.length], before);
  find("[data-trakt-close]").click();
  assert.equal(document.activeElement, button());
  await open(series);
  await press(button());
  assert.match(requests.at(-1).url, /shows\/tt1234567\/comments\/likes/);
  find("[data-trakt-clear]").click();
  assert.ok(find("input"));
  assert.equal(find("input").value || "", "");
  assert.ok(!reader().textContent.includes("ending"));
  document.activeElement.dispatchEvent(keydown("Escape"));
  assert.equal(reader(), null);
  assert.equal(document.activeElement, button());
});

test("episode reader conceals all text, marks inline spoilers and treats hostile text and external media as inert", async () => {
  reply = () => Response.json([row, { ...row, id: 44, review: true, comment: "Clean review text" }]);
  await open(series);
  await press(action("open-episode"));
  await press(button());
  await load();
  assert.match(requests[0].url, /shows\/tt1234567\/seasons\/1\/episodes\/2\/comments\//);
  assert.doesNotMatch(reader().innerHTML, /ending|Clean review text|example.invalid/);
  assert.match(find("[data-trakt-toggle]").textContent, /spoiler/i);
  assert.equal(find("svg, a, img, iframe"), null);
  const toggle = find("[data-trakt-toggle]");
  toggle.click();
  assert.match(reader().textContent, /ending/);
  assert.equal(find("svg, a, img, iframe"), null);
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  toggle.click();
  assert.doesNotMatch(reader().innerHTML, /ending/);
  assert.equal(requests.length, 1);
});

test("user-driven paging and sorting always re-conceal, reset the page and reject stale controls", async () => {
  await open();
  await press(button());
  await load();
  find("[data-trakt-toggle]").click();
  const old = find("[data-trakt-next]");
  old.click();
  await tick();
  assert.match(requests[1].url, /likes\?page=2&limit=10/);
  assert.doesNotMatch(reader().innerHTML, /ending/);
  assert.ok(reader().contains(document.activeElement));
  old.click();
  assert.equal(requests.length, 2);
  find('[data-trakt-sort="newest"]').click();
  await tick();
  assert.match(requests[2].url, /newest\?page=1&limit=10/);
  find("[data-trakt-next]").click();
  await tick();
  find("[data-trakt-prev]").click();
  await tick();
  assert.match(requests[4].url, /newest\?page=1&limit=10/);
  assert.equal(requests.length, 5);
});

test("announces empty and retry states, without fetching on focus, a held remote key or a redraw", async () => {
  const later = deferred();
  fixture.trailer = later.promise;
  await open();
  await press(button());
  const field = find("input");
  later.resolve("https://example.invalid/preview.mp4");
  await tick();
  assert.equal(find("input"), field);
  assert.equal(requests.length, 0);
  reply = () => new Response("ignored diagnostics", { status: 503 });
  await load();
  assert.match(reader().textContent, /try again|retry/i);
  assert.doesNotMatch(reader().textContent, /ignored diagnostics/);
  reply = () => Response.json([]);
  const retry = find("[data-trakt-retry]");
  retry.focus();
  retry.dispatchEvent(keydown("Enter", { repeat: true }));
  assert.equal(requests.length, 1);
  retry.dispatchEvent(keydown("Enter"));
  await tick();
  assert.match(reader().textContent, /no .*comments/i);
  assert.equal(requests.length, 2);
  assert.equal(controllerNavigate("back"), true);
  assert.equal(reader(), null);
  assert.equal(document.activeElement, button());
});

test("TV Back, navigation and private playback abort stalled reads. Late data never reaches another page", async () => {
  for (const end of [() => document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode: 461 })),
    () => document.activeElement.dispatchEvent(keydown("Unidentified", { keyCode: 10009 })),
    () => open(series), () => press(action("private-playback")), () => closeDetail()]) {
    const later = deferred();
    reply = () => later.promise;
    await open();
    await press(button());
    if (find("input")) await load();
    const { signal } = requests.at(-1).options;
    await end();
    assert.equal(reader(), null);
    assert.equal(signal.aborted, true);
    later.resolve(answer());
    await tick();
    assert.equal(reader(), null);
  }
});

test("profile, storage and page lifecycle changes retire the old client ID, even after a switch back", async () => {
  for (const change of [new Event("vortx:profile-changed"), new Event("pagehide"), Object.assign(new Event("storage"), { key: roster })]) {
    await open();
    await press(button());
    await load();
    find("[data-trakt-toggle]").click();
    window.dispatchEvent(change);
    assert.equal(reader(), null);
    await open();
    await press(button());
    assert.ok(find("input"));
    assert.ok(!reader().textContent.includes("ending"));
    closeDetail();
  }
  assert.equal(requests.length, 3);
});

test("a queued trigger or late page cannot follow a hash change while the old Detail stays mounted", async () => {
  await open();
  await press(button());
  await load();
  find("[data-trakt-close]").click();
  for (const [meta, hash] of [[movie, "#/detail/movie/tt9876543"], [series, "#/watch/series/" + id + "?s=1&e=4"]]) {
    await open(meta);
    const old = button();
    location.hash = hash;
    location.href = location.origin + "/" + hash;
    await press(old);
    assert.equal(requests.length, 1);
    assert.equal(reader(), null);
  }
  await open();
  const later = deferred();
  reply = () => later.promise;
  await press(button());
  location.hash = "#/library";
  location.href = location.origin + "/" + location.hash;
  window.dispatchEvent(new Event("hashchange"));
  assert.equal(requests.at(-1).options.signal.aborted, true);
  later.resolve(answer());
  await tick();
  assert.equal(reader(), null);
});

test("a contradictory episode hint blocks only that episode, before projection strips the hint", async () => {
  for (const hint of [{ parentId: "tt9999999" }, { seriesId: "tt9999999" }, { metaId: "tt9999999" },
    { videoId: "tt1234567:1:3" }, { season: 3 }, { episode: 4 }, { isTrailer: true }]) {
    await open({ ...series, videos: [{ ...ep, behaviorHints: hint }] });
    assert.ok(button());
    await press(action("open-episode"));
    assert.equal(button(), null, JSON.stringify(hint));
  }
  await open({ ...series, videos: [{ ...ep, behaviorHints: { parentId: id, season: 1, episode: 2 } }] });
  await press(action("open-episode"));
  assert.ok(button());
});

test("long comment scrolls with TV D-pad and controller, with Tab confined to the modal", async () => {
  reply = () => Response.json([{ ...row, comment: "word ".repeat(3000) }]);
  await open();
  await press(button());
  const field = find("input");
  field.value = client;
  field.dispatchEvent(keydown("Enter"));
  await tick();
  const first = find("[data-trakt-close]"), last = find("[data-trakt-clear]");
  first.focus();
  first.dispatchEvent(keydown("Tab", { shiftKey: true }));
  assert.equal(document.activeElement, last);
  last.dispatchEvent(keydown("Tab"));
  assert.equal(document.activeElement, first);
  const toggle = find("[data-trakt-toggle]");
  toggle.focus();
  controllerNavigate("select");
  const text = find("[data-trakt-body]");
  assert.equal(document.activeElement, text);
  Object.assign(text, { clientHeight: 100, scrollHeight: 500 });
  text.dispatchEvent(keydown("ArrowDown"));
  assert.equal(text.scrollTop, 80);
  controllerNavigate("moveDown");
  controllerNavigate("moveUp");
  assert.equal(text.scrollTop, 80);
  assert.equal(document.activeElement, text);
  assert.equal(requests.length, 1);
});

test("a projection change retires revealed text immediately, including a newly restricted profile", async () => {
  await open();
  await press(button());
  await load();
  find("[data-trakt-toggle]").click();
  activeProfile().restricted = true;
  window.dispatchEvent(new Event("vortx:library-changed"));
  assert.equal(reader(), null);
});

test("a cleared ID aborts a stalled read, with no stale repaint or background retry", async () => {
  await open();
  await press(button());
  const later = deferred();
  reply = () => later.promise;
  await load();
  find("[data-trakt-clear]").click();
  assert.equal(requests[0].options.signal.aborted, true);
  later.resolve(answer());
  await tick();
  assert.ok(find("input"));
  assert.equal(find("[data-trakt-toggle]"), null);
  assert.equal(requests.length, 1);
});

test("an old episode activation cannot replace Detail behind an open reader", async () => {
  await open(series);
  const old = action("open-episode");
  await press(button());
  await handleDetailClick(old);
  await tick();
  assert.ok(reader());
  assert.ok(action("open-episode"));
  assert.equal(requests.length, 0);
});

test("even an externally detached reader is retired on navigation, without an orphan request or trapped focus", async () => {
  const stalled = deferred();
  reply = () => stalled.promise;
  await open();
  await press(button());
  await load();
  reader().remove();
  await open(series);
  const aborted = requests[0].options.signal.aborted;
  stalled.resolve(answer());
  await tick();
  assert.equal(aborted, true);
  reply = answer;
  await press(button());
  assert.ok(reader());
});

test("a throttle explains the wait and repeated Retry sends nothing until the deadline", async t => {
  let now = 123456;
  t.mock.method(Date, "now", () => now);
  reply = () => new Response("", { status: 429, headers: { "Retry-After": "17" } });
  await open();
  await press(button());
  await load();
  assert.match(find('[role="status"]').textContent, /17 seconds/);
  find("[data-trakt-retry]").click();
  await tick();
  assert.equal(requests.length, 1);
  now += 17000;
  await tick();
  assert.equal(requests.length, 1);
  reply = answer;
  find("[data-trakt-retry]").click();
  await tick();
  assert.equal(requests.length, 2);
  assert.ok(find("[data-trakt-toggle]"));
});

for (const first of ["season", "reader"]) {
  test("only one detail dialog takes focus when queued actions start with " + first, async () => {
    await open({ ...series, videos: [ep, { ...ep, id: id + ":1:1", episode: 1, title: "Intro" }] });
    const launch = host.querySelector("[data-season-import]");
    assert.ok(launch);
    const read = button();
    if (first === "season") {
      launch.click();
      assert.ok(document.querySelector(".season-files"));
      await handleDetailClick(read);
      assert.equal(reader(), null);
    } else {
      await press(read);
      assert.ok(reader());
      launch.click();
      assert.equal(document.querySelector(".season-files"), null);
    }
  });
}

test("a changed adult roster blocks submission and a lost account session aborts the request", async () => {
  await open();
  await press(button());
  localStorage.setItem(roster, JSON.stringify([{ ...viewer, kids: true }]));
  await load();
  assert.equal(reader(), null);
  assert.equal(requests.length, 0);
  localStorage.setItem(roster, JSON.stringify([viewer]));
  await open();
  await press(button());
  const later = deferred();
  reply = () => later.promise;
  await load();
  window.dispatchEvent(Object.assign(new Event("storage"), { key: "vortx.session.v1" }));
  assert.equal(reader(), null);
  assert.equal(requests.at(-1).options.signal.aborted, true);
  later.resolve(answer());
  await tick();
  assert.equal(reader(), null);
});
