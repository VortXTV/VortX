import { Storage } from "./auth-adoption.fixtures.mjs";
import test, { afterEach } from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Real installed list, metadata client, detail view, link handling and stream requests. No live transports.
const mocks = {
  "../lib/player": `export const play=async(url,title,options)=>globalThis.plays.push({url,title,options});
    export const currentPlayToken=()=>1, setSkipSegments=()=>{}, close=()=>{}, isPlayerOpen=()=>false;`,
  "../lib/nativePlayer": "export const playNative=async()=>{}, releaseNative=()=>{};",
  "../lib/trailer": 'export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>"en";',
  "../lib/skip": "export const fetchSkipSegments=async()=>[];",
  "./board": 'export const posterCard=()=>"";',
};
registerHooks({ resolve(specifier, context, next) {
  if (context.parentURL?.endsWith("/views/detail.ts") && mocks[specifier]) {
    return { url: "data:text/javascript," + encodeURIComponent(mocks[specifier]), shortCircuit: true };
  }
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  }
  return next(specifier, context);
} });

globalThis.HTMLElement = class extends EventTarget {};
globalThis.document = createFakeDom({ Base: HTMLElement }).document;
// Real provider-order admission needs an empty browser tab, distinct from inaccessible storage.
globalThis.sessionStorage = new Storage();
globalThis.location = { hash: "#/", href: "https://web.vortx.tv/", origin: "https://web.vortx.tv" };
globalThis.history = { replaceState(_s, _t, url) { location.hash = url; } };
const saved = new Map();
globalThis.localStorage = { getItem: k => saved.get(k) ?? null, setItem: (k, v) => saved.set(k, v), removeItem: k => saved.delete(k) };
const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts");
const { fetchTopPicks, detailMeta } = await import("./addon.ts");
const { isDesktop } = await import("./desktop.ts");
const store = await import("./store.ts");
const { activeProfile } = await import("./profiles.ts");
const tick = () => new Promise(resolve => setImmediate(resolve));
const host = document.createElement("div");
document.body.appendChild(host);
const control = action => host.querySelector(`[data-action="${action}"]`);
const choice = () => control("find-episodes");
const route = "#/watch/series/tt9?s=1&e=2&t=90&play=1";
const title = { id: "tt9", type: "series", name: "Original", description: "Approved description", videos: [] };
const episode = { id: "tt9:1:2", season: 1, episode: 2, title: "The second", streams: [{ url: "https://never.invalid" }] };
const donor = { ...title, name: "Replacement", description: "Different", videos: [episode], trailerStreams: [{ ytId: "abcdefghijk" }] };
const addon = (id, resources = ["meta"]) => ({
  transportUrl: `https://${id}.invalid/key/manifest.json`, manifest: { id, name: id, resources },
});
const providers = [addon("first"), addon("movie", [{ name: "meta", types: ["movie"] }]),
  addon("prefix", [{ name: "meta", idPrefixes: ["other"] }]), addon("second"), addon("third"), addon("sources", ["stream"])];
function permit(list) {
  saved.set("vortx.web.addons.v1", JSON.stringify(list.map(a => a.transportUrl)));
}
function setup(list = providers) {
  const f = { requests: [], list, account: 1, answers: { first: title, second: donor, third: donor } };
  globalThis.plays = [];
  globalThis.fetch = async url => {
    const { hostname, pathname } = new URL(url);
    const id = hostname.split(".")[0];
    f.requests.push(id + pathname.replace("/key", ""));
    if (id === "sources" || f.extraRows?.has(id)) {
      if (f.stream) await f.stream;
      return Response.json({ streams: f.extraRows?.get(id) ?? f.rows ?? [{ url: "https://video.invalid", name: "Film 1080p" }] });
    }
    const meta = await f.answers[id];
    if (meta instanceof Error) throw meta;
    return Response.json({ meta });
  };
  store.registerCwSyncPusher(null, () => { const account = f.account; return () => account === f.account; });
  permit(list);
  f.open = async (hash = route) => {
    location.hash = hash;
    await openDetail(host, list, "series", "tt9");
    await tick();
  };
  return f;
}
async function press(button) {
  assert.ok(button, "the requested action is available");
  await handleDetailClick(button);
  await tick();
}
afterEach(() => {
  closeDetail();
  document.documentElement.classList.remove("tv");
  document.activeElement = document.body;
  store.setNativeAccountProjection(null);
  for (const key of ["restricted", "kids", "nativeBinding", "badgeAccount"]) delete activeProfile()[key];
});

test("Detail with real account admission handles a guest quota failure and an unreadable selector", async t => {
  const f = setup([providers[0], providers.at(-1)]);
  const roster = "vortx.web.profiles.v1", active = "vortx.web.activeProfile.v1", progress = "vortx.web.cw.v1";
  const { setItem, getItem } = localStorage;
  const tab = globalThis.sessionStorage;
  globalThis.sessionStorage = { getItem: () => null };
  localStorage.setItem = (key, value) => {
    if (key === roster) throw new Error("quota");
    setItem(key, value);
  };
  try {
    await import("./account.ts"); // Install the real player and detail admission after setup.
    const owner = activeProfile();
    const first = store.captureProgressAdmission();
    await t.test("a first in-memory guest can open the title without saving or resuming inherited history", async () => {
      assert.equal(saved.has(roster), false);
      saved.set(progress, JSON.stringify([{ ...title, resumeId: "tt9", position: 45, duration: 120, updatedAt: 8 }]));
      const before = [...saved];
      await f.open();
      assert.match(host.textContent, /Approved description/);
      assert.deepEqual(f.requests, ["first/meta/series/tt9.json"]);
      assert.equal(store.cwPosition("tt9"), 0);
      assert.deepEqual(store.cwProgressForEpisodes(["tt9"]), [0]);
      assert.equal(store.toggleLibrary(title), false);
      store.recordProgress(title, 20, 120, first);
      assert.deepEqual([...saved], before);
      f.answers.first = { ...title, videos: [episode] };
      await f.open();
      assert.equal(f.requests.at(-1), "sources/stream/series/tt9:1:2.json");
      assert.deepEqual(plays, []);
      await press(control("play-best"));
      assert.equal(plays[0].url, "https://video.invalid");
      assert.equal(plays[0].options.startSeconds, 90);
      f.answers.first = title;
    });
    localStorage.setItem = setItem;
    saved.delete(progress);
    saved.set(roster, JSON.stringify([owner, { id: "other", name: "Other" }]));
    saved.set(active, "other");
    await t.test("an unreadable existing selection stops explicitly, then a fresh confirmed open succeeds", async () => {
      assert.equal(first(), false);
      f.requests.length = 0;
      localStorage.getItem = key => {
        if (key === active) throw new Error("unreadable");
        return getItem(key);
      };
      await f.open();
      assert.match(host.textContent, /Could not load this title/);
      assert.deepEqual(f.requests, []);
      assert.equal(store.toggleLibrary(title), false);
      store.recordProgress(title, 20, 120, first);
      assert.equal(saved.has(progress), false);
      localStorage.getItem = getItem;
      saved.set(active, owner.id);
      await f.open();
      assert.match(host.textContent, /Approved description/);
      assert.deepEqual(f.requests, ["first/meta/series/tt9.json"]);
    });
  } finally {
    Object.assign(localStorage, { setItem, getItem });
    globalThis.sessionStorage = tab;
    saved.delete(progress);
    saved.delete(active);
  }
});

for (const videos of [undefined, [], "bad", [null, { id: "tt9" }]]) {
  test("a series without episodes never offers movie playback or asks for series streams: " + JSON.stringify(videos), async () => {
    const f = setup([providers[0], providers.at(-1)]);
    f.answers.first = { ...title, videos };
    await f.open();
    assert.deepEqual(f.requests, ["first/meta/series/tt9.json"]);
    assert.match(host.textContent, /Approved description/);
    assert.match(host.textContent, /No episodes/i);
    assert.equal(choice(), null);
    assert.equal(control("play-best"), null);
    assert.equal(control("refresh-sources"), null);
    assert.equal(location.hash, route);
    assert.deepEqual(plays, []);
  });
}

for (const desktop of [false, true]) {
  test("a viewer can recover the linked episode once from an installed add-on " + (desktop ? "in the desktop shell" : "on web"), async () => {
    if (desktop) globalThis.__TAURI__ = { core: { invoke: () => assert.fail("no native commands") } };
    try {
      const f = setup();
      assert.equal(isDesktop(), desktop);
      await f.open();
      assert.deepEqual(f.requests, ["first/meta/series/tt9.json"]);
      assert.equal(choice()?.tagName, "BUTTON");
      assert.equal(document.activeElement, choice());
      await press(choice());
      assert.deepEqual(f.requests, ["first/meta/series/tt9.json", "second/meta/series/tt9.json", "sources/stream/series/tt9:1:2.json"]);
      assert.match(host.textContent, /Original/);
      assert.match(host.textContent, /The second/);
      assert.doesNotMatch(host.innerHTML, /Replacement|never.invalid|\/key\//);
      assert.match(control("play-best").textContent, /Play from 1:30/);
      assert.deepEqual(plays, []);
      assert.equal(location.hash, route);
      await press(control("play-best"));
      assert.equal(plays[0].options.startSeconds, 90);
      assert.equal(plays[0].url, "https://video.invalid");
      assert.equal(location.hash, "#/watch/series/tt9?s=1&e=2");
      await press(control("close-episode"));
      assert.match(host.textContent, /Approved description/);
      assert.equal(control("play-trailer"), null);
      assert.equal(choice(), null);
    } finally { delete globalThis.__TAURI__; }
  });
}

test("a delayed episode supplier cannot replace the selected title's roles and writer", async () => {
  const f = setup();
  f.answers.first = { ...title, cast: [{ name: " Ada ", character: "Captain", url: "https://hidden.invalid" },
    "Ben", null, 7, { name: "Cy", roles: [{ character: "Pilot" }] }, "https://hidden.invalid", "x".repeat(161)],
    director: "Director", writer: [{ name: "Author" }],
    links: [{ category: "Actor", name: "Dana", role: "Doctor" }, { category: "Writer", name: "Author" }] };
  const pending = Promise.withResolvers();
  f.answers.second = pending.promise;
  const check = () => {
    for (const text of ["Ada", "Captain", "Ben", "Cy", "Pilot", "Dana", "Doctor", "Author"]) assert.ok(host.textContent.includes(text), text);
    assert.doesNotMatch(host.innerHTML, /hidden\.invalid|Replacement|Other writer/);
    assert.deepEqual(plays, []);
  };
  await f.open("#/detail/series/tt9");
  check();
  const request = press(choice());
  await tick();
  check();
  pending.resolve({ ...donor, cast: ["Replacement"], writers: ["Other writer"] });
  await request;
  check();
  assert.ok(control("open-episode"));
});

test("credits discard hidden metadata before indexing cast, guests, roles or crew", () => {
  const allowed = { name: "Visible actor", roles: [{ character: "Hidden part", hidden: true }, { character: "Visible part" }] };
  const meta = detailMeta({ ...title, cast: [allowed, { name: "Hidden actor", restricted: true }],
    credits: { hidden: true, actors: ["Hidden actor group"], director: "Hidden director" },
    writers: [{ name: "Hidden writer", behaviorHints: { hidden: true } }, "Visible writer"],
    links: [{ category: "cast", name: "Hidden link", restricted: true }]
  }, "series", "tt9");
  assert.deepEqual(meta.detailCredits, {
    cast: [{ name: "Visible actor", character: "Visible part" }], directors: [], writers: ["Visible writer"]
  });
});

test("a failed first provider falls back as one page and legacy credits stay bounded", async () => {
  const f = setup();
  f.answers.first = new Error("unavailable");
  f.answers.second = { ...title, cast: ["Old name"], writer: "Old writer" };
  await f.open("#/detail/series/tt9");
  assert.match(host.textContent, /Old name/);
  assert.match(host.textContent, /Old writer/);
  const meta = detailMeta({ ...title, cast: Array.from({ length: 200 }, (_, i) => "Actor " + i),
    writers: [false, {}, "https://hidden.invalid", "Author"], director: 7 }, "series", "tt9");
  assert.equal(meta.detailCredits.cast.length, 64);
  assert.deepEqual(meta.detailCredits.writers, ["Author"]);
  assert.equal(JSON.stringify(meta).includes("hidden.invalid"), false);
});

test("the remote can reach a real button and follow it to the episode list without a stream lookup", async () => {
  const f = setup();
  document.documentElement.classList.add("tv");
  await f.open("#/detail/series/tt9");
  assert.ok(choice());
  choice().focus();
  await press(choice());
  assert.equal(document.activeElement, control("open-episode"));
  assert.equal(f.requests.length, 2);
  assert.match(host.textContent, /Approved description/);
  assert.doesNotMatch(host.innerHTML, /Different|Replacement|never.invalid/);
  await press(control("open-episode"));
  assert.equal(f.requests.at(-1), "sources/stream/series/tt9:1:2.json");
});

for (const [label, peer] of Object.entries({
  "wrong title": { ...donor, id: "tt8" }, "wrong type": { ...donor, type: "movie" },
  "bad name": { ...donor, name: {} }, "empty list": title, "failed request": new Error("unavailable"),
  "malformed episodes": { ...donor, videos: [null, 2, [], {}, ...[
    { id: " " }, { id: "tt9" }, { id: "\ud800" }, { id: "https://never.invalid" }, { id: "tt8:1:2" },
    { episode: 0 }, { episode: 1.5 }, { season: -1 }, { season: "1" }, { season: null },
  ].map(change => ({ ...episode, ...change }))] },
  "duplicate ID": { ...donor, videos: [episode, { ...episode, episode: 3 }] },
  "ambiguous number": { ...donor, videos: [episode, { ...episode, id: "other" }] },
})) {
  test("one press tries just one eligible add-on and keeps the link after " + label, async () => {
    const f = setup();
    f.answers.second = peer;
    await f.open();
    await press(choice());
    assert.deepEqual(f.requests, ["first/meta/series/tt9.json", "second/meta/series/tt9.json"]);
    assert.match(host.textContent, /Approved description/);
    assert.equal(control("open-episode"), null);
    assert.equal(control("play-best"), null);
    assert.equal(location.hash, route);
    await press(choice());
    assert.deepEqual(f.requests.slice(2), ["third/meta/series/tt9.json", "sources/stream/series/tt9:1:2.json"]);
    assert.match(control("play-best").textContent, /Play from 1:30/);
  });
}

test("an earlier metadata miss and a duplicate installation are never retried as a manual choice", async () => {
  const f = setup([providers[0], providers[3], providers[3], providers[4]]);
  f.answers.first = null;
  f.answers.second = title;
  f.answers.third = title;
  await f.open();
  await press(choice());
  assert.deepEqual(f.requests, ["first/meta/series/tt9.json", "second/meta/series/tt9.json", "third/meta/series/tt9.json"]);
  assert.equal(choice(), null);
  assert.match(host.textContent, /No episodes/i);
});

test("a different valid episode remains selectable but cannot inherit the missing episode's time", async () => {
  const f = setup();
  f.answers.second = { ...donor, videos: [null, { ...episode, id: "opaque", episode: 1, title: {}, released: [], thumbnail: 3 }] };
  await f.open();
  await press(choice());
  assert.equal(f.requests.length, 2);
  await press(control("open-episode"));
  await press(control("play-best"));
  assert.equal(plays[0].options.startSeconds, undefined);
  assert.equal(location.hash, route);
});

for (const [label, retire] of Object.entries({
  account: f => ++f.account, profile: () => { activeProfile().nativeBinding = "new"; },
  owner: () => { activeProfile().badgeAccount = "new"; }, kids: () => { activeProfile().kids = true; },
  restricted: () => { activeProfile().restricted = true; }, removed: () => permit([providers[0]]),
  blocked: () => store.blockNativeAccountProjection("blocked"), closed: () => closeDetail(),
  replaced: async f => { f.answers.first = { ...title, name: "Other overlay" }; await f.open(); },
})) {
  test("a queued action and a late reply cannot follow a retired detail: " + label, async () => {
    const f = setup();
    const pending = Promise.withResolvers();
    f.answers.second = pending.promise;
    await f.open();
    const button = choice();
    assert.ok(button);
    const finding = handleDetailClick(button);
    await tick();
    assert.equal(f.requests.length, 2);
    await handleDetailClick(button);
    assert.equal(f.requests.length, 2, "repeat presses are ignored");
    await retire(f);
    const before = host.innerHTML;
    const count = f.requests.length;
    await handleDetailClick(button);
    pending.resolve(donor);
    await finding;
    await tick();
    assert.equal(host.innerHTML, before);
    assert.equal(f.requests.length, count);
    assert.equal(location.hash, route);
  });
}

test("children cannot initiate an extra request and an uninstalled add-on is never contacted", async () => {
  const f = setup();
  activeProfile().kids = true;
  await f.open();
  assert.equal(choice(), null);
  delete activeProfile().kids;
  await f.open();
  const old = choice();
  assert.ok(old);
  permit([providers[0]]);
  await press(old);
  assert.deepEqual(f.requests, ["first/meta/series/tt9.json", "first/meta/series/tt9.json"]);
});

test("a revoked add-on cannot publish even after the selected episode began finding sources", async () => {
  const f = setup();
  await f.open();
  const pending = Promise.withResolvers();
  f.stream = pending.promise;
  const button = choice();
  assert.ok(button);
  const finding = handleDetailClick(button);
  await tick();
  assert.equal(f.requests.at(-1), "sources/stream/series/tt9:1:2.json");
  permit([providers[0]]);
  const before = host.innerHTML;
  pending.resolve();
  await finding;
  await tick();
  assert.equal(host.innerHTML, before);
  assert.equal(control("play-best"), null);
});

test("late episode replies never redraw an active trailer or a detached detail", async () => {
  for (const action of ["trailer", "detach"]) {
    const f = setup();
    const pending = Promise.withResolvers();
    f.answers.first = { ...title, trailerStreams: [{ ytId: "abcdefghijk" }] };
    f.answers.second = pending.promise;
    await f.open();
    assert.ok(choice());
    const finding = handleDetailClick(choice());
    await tick();
    if (action === "trailer") await press(control("play-trailer"));
    else host.remove();
    const before = host.innerHTML;
    pending.resolve(donor);
    await finding;
    await tick();
    try {
      assert.equal(f.requests.length, 2);
      assert.equal(host.innerHTML, before);
      if (action === "trailer") {
        await press(control("close-trailer"));
        assert.ok(choice());
        await press(choice());
        assert.equal(f.requests[2], "third/meta/series/tt9.json");
      }
    } finally {
      closeDetail();
      if (!host.isConnected) document.body.appendChild(host);
    }
  }
});

test("ambiguous entries cannot hide a different, valid episode on the original page", async () => {
  const f = setup();
  f.answers.first = { ...title, videos: [episode, { ...episode, episode: 1, id: "one" }, { ...episode, episode: 1, id: "other" }] };
  await f.open();
  assert.match(host.textContent, /The second/);
  assert.equal(f.requests.at(-1), "sources/stream/series/tt9:1:2.json");
  assert.equal(choice(), null);
});

test("a removed candidate cannot be fetched via the retained list after the live list changes", async () => {
  const f = setup([...providers]);
  await f.open();
  const old = choice();
  f.list.splice(3, 1);
  permit(f.list);
  await press(old);
  assert.deepEqual(f.requests, ["first/meta/series/tt9.json"]);
});

for (const provider of ["first", "second"]) {
  test("discarded conflicts never make next season look adjacent on " + provider, async () => {
    const f = setup();
    f.answers[provider] = { ...title, videos: [
      { id: "tt9:1:1", season: 1, episode: 1 }, episode, { ...episode, id: "other" },
      { id: "tt9:2:1", season: 2, episode: 1 },
    ] };
    await f.open("#/watch/series/tt9?s=1&e=1");
    if (provider === "second") await press(choice());
    await press(control("play-best"));
    const { options } = plays[0];
    const before = [...f.requests];
    options.onPrepareNextEpisode?.();
    await tick();
    assert.deepEqual(f.requests, before);
    options.onNextEpisode();
    await tick();
    assert.deepEqual(f.requests, before);
    assert.ok(control("open-episode"), "return to viewer choice");
    assert.equal(plays.length, 1);
  });
}

test("the original listing keeps partial episodes manual and retains their artwork", async () => {
  const f = setup();
  f.answers.first = { ...title, videos: [
    { id: "legacy", episode: 1, title: "Original episode", thumbnail: "https://art.invalid/allowed" },
  ] };
  await f.open();
  assert.equal(choice(), null);
  assert.doesNotMatch(host.innerHTML, /Original episode|art.invalid/);
  host.querySelector(".episode").dispatchEvent(new FakeEvent("pointermove", { pointerType: "mouse" }));
  assert.match(host.textContent, /Original episode/);
  assert.match(host.innerHTML, /art.invalid/);
  assert.equal(f.requests.length, 1, "no deep link landing without both numbers");
  await press(control("open-episode"));
  assert.equal(f.requests.at(-1), "sources/stream/series/legacy.json");
  await press(control("play-best"));
  assert.equal(plays[0].options.startSeconds, undefined);
  assert.equal(plays[0].options.onPrepareNextEpisode, undefined);
});

test("an alternate episode cannot inject a thumbnail into either view", async () => {
  const f = setup();
  f.answers.second = { ...donor, videos: [{ ...episode, thumbnail: "https://never.invalid/tracking.jpg" }] };
  await f.open("#/detail/series/tt9");
  await press(choice());
  assert.doesNotMatch(host.innerHTML, /never.invalid/);
  await press(control("open-episode"));
  assert.doesNotMatch(host.innerHTML, /never.invalid/);
});

for (const id of ["tt8", "imdb:tt9", "tmdb:tv:82", "kitsu:7", "imdb:tt8:1:2", "../tt8", "magnet:?xt=invalid", "tt9:1"]) {
  test("a provider title or wrong series id cannot become a linked episode: " + id, async () => {
    const f = setup();
    f.answers.second = { ...donor, videos: [{ ...episode, id }] };
    await f.open();
    await press(choice());
    assert.equal(f.requests.length, 2);
    assert.equal(control("open-episode"), null);
    assert.equal(location.hash, route);
    assert.ok(choice());
  });
}

test("a conflicting malformed duplicate cannot carry the original episode's link", async () => {
  const f = setup();
  f.answers.second = { ...donor, videos: [episode, { ...episode, season: "1", episode: 3 }] };
  await f.open();
  await press(choice());
  assert.equal(f.requests.length, 2);
  assert.equal(control("open-episode"), null);
  assert.equal(location.hash, route);
});

test("an initial refusal shows an unavailable title without fetching anything", async () => {
  const f = setup([]);
  activeProfile().restricted = true;
  await f.open();
  assert.deepEqual(f.requests, []);
  assert.match(host.textContent, /Could not load this title/);
});

test("a revoked initial request can dismiss its own loading notice only", async () => {
  const f = setup();
  const first = Promise.withResolvers();
  f.answers.first = first.promise;
  const opening = f.open();
  await tick();
  permit([]);
  first.resolve(title);
  await opening;
  assert.equal(f.requests.length, 1);
  assert.match(host.textContent, /Could not load this title/);
});

test("saved transport whitespace is normalized just as when loading the installed list", async () => {
  const f = setup();
  permit(providers.map(a => ({ ...a, transportUrl: a.transportUrl + " " })));
  await f.open();
  assert.deepEqual(f.requests, ["first/meta/series/tt9.json"]);
  assert.ok(choice());
});

for (const [label, changed] of Object.entries({
  remake: { releaseInfo: "2021–2024" },
  "corrupt date": { releaseInfo: "19850" },
  "schedule instead of episodes": { behaviorHints: { hasScheduledVideos: true } },
  "live title": { isLive: true },
  "live event": { videos: [{ ...episode, type: "event" }] },
  "live episode": { videos: [{ ...episode, isLive: true }] },
  "upcoming episode": { videos: [{ ...episode, released: "2999-10-01T00:00:00.000Z" }] },
})) {
  test("alternate metadata remains unavailable for " + label, async () => {
    const f = setup();
    f.answers.first = { ...title, releaseInfo: "1985–91" };
    f.answers.second = { ...donor, ...changed };
    f.answers.third = { ...donor, releaseInfo: " 1985 " };
    await f.open();
    await press(choice());
    assert.equal(f.requests.length, 2);
    assert.equal(control("open-episode"), null);
    assert.equal(location.hash, route);
    await press(choice());
    assert.equal(f.requests.at(-1), "sources/stream/series/tt9:1:2.json");
    assert.match(control("play-best").textContent, /Play from 1:30/);
  });
}

test("a scheduled original keeps its display without offering a different episode list", async () => {
  const f = setup();
  f.answers.first = { ...title, behaviorHints: { hasScheduledVideos: true } };
  await f.open();
  assert.match(host.textContent, /Approved description/);
  assert.equal(choice(), null);
  assert.equal(f.requests.length, 1);
});

test("a primary episode for a different named series cannot spend the link", async () => {
  const f = setup();
  f.answers.first = { ...title, videos: [{ ...episode, id: "tt8:1:2" }] };
  await f.open();
  assert.equal(f.requests.length, 1);
  assert.equal(control("play-best"), null);
  assert.equal(location.hash, route);
});

test("complete series, movies and background recommendations need no additional metadata step", async () => {
  const f = setup();
  await fetchTopPicks(providers, [title], new Set());
  assert.deepEqual(f.requests, [], "background requests require a viewer and an installed genre source");
  f.answers.first = donor;
  await f.open();
  assert.equal(choice(), null);
  assert.equal(f.requests.at(-1), "sources/stream/series/tt9:1:2.json");
  f.answers.first = { id: "tt5", type: "movie", name: "Film" };
  await openDetail(host, providers, "movie", "tt5");
  await tick();
  assert.equal(f.requests.at(-1), "sources/stream/movie/tt5.json");
  assert.ok(control("play-best"));
  assert.equal(f.requests.some(url => url.startsWith("second")), false);
});

test("stall review reads only this installed episode, keeps search, and retires if the installation is removed", async t => {
  const previous = globalThis.sessionStorage;
  globalThis.sessionStorage = { getItem: () => null };
  t.after(() => { globalThis.sessionStorage = previous; });
  const f = setup([providers[0], providers.at(-1)]);
  f.answers.first = { ...title, videos: [episode] };
  f.rows = [1080, 720].map(height => ({ name: height + "p WEB-DL English", url: "https://video.invalid/" + height,
    behaviorHints: { bingeGroup: "release" } }));
  await f.open();
  await press(control("toggle-sources"));
  const input = host.querySelector(".source-query");
  const search = text => { input.value = text; input.dispatchEvent({ type: "input" }); };
  search("1080p");
  await press(control("play-stream"));
  assert.equal(plays[0].url, f.rows[0].url);
  const { url, options } = plays[0];
  options.onSourceOutcome(url, { kind: "played", width: 1920, height: 1080 });
  const before = [...f.requests];
  assert.equal(options.continuity.reviewLower(url, 1080), null);
  assert.equal(input.value, "1080p");
  search("English");
  const offer = options.continuity.reviewLower(url, 1080);
  assert.equal(offer?.resolution, 720);
  assert.equal(input.value, "English");
  permit([providers[0]]);
  offer.play(33);
  assert.equal(plays.length, 1);
  assert.deepEqual(f.requests, before);
});

test("an unplayable accepted switch keeps the visible search and offers the existing episode's choices", async t => {
  const previous = globalThis.sessionStorage;
  globalThis.sessionStorage = { getItem: () => null };
  t.after(() => { globalThis.sessionStorage = previous; });
  const f = setup([providers[0], providers.at(-1)]);
  f.answers.first = { ...title, videos: [episode] };
  f.rows = [1080, 720].map(height => ({ name: height + "p WEB-DL English", url: "https://video.invalid/" + height,
    behaviorHints: { bingeGroup: "release" } }));
  await f.open();
  await press(control("toggle-sources"));
  const input = host.querySelector(".source-query");
  input.value = "English";
  input.dispatchEvent({ type: "input" });
  await press(control("play-stream"));
  const { url, options } = plays[0];
  options.onSourceOutcome(url, { kind: "played", width: 1920, height: 1080 });
  const before = [...f.requests];
  options.continuity.reviewLower(url, 1080).play(111);
  const next = plays[1].options;
  assert.equal(next.startSeconds, undefined);
  assert.equal(next.continuity.requiredStart, 111);
  assert.equal(next.continuity.automatic(), true);
  next.continuity.choose();
  assert.equal(host.querySelector(".source-query").value, "English");
  assert.ok(control("play-stream"));
  assert.deepEqual(f.requests, before);
});

async function playStallingEpisode(hint = {}) {
  const list = [providers[0], providers.at(-1), addon("spare", ["stream"])];
  const f = setup(list);
  f.answers.first = { ...title, videos: [{ ...episode, ...hint }] };
  f.rows = [1080, 720].map(height => ({ name: height + "p WEB-DL English", url: "https://video.invalid/" + height,
    behaviorHints: { bingeGroup: "release" } }));
  await f.open();
  await press(control("play-best"));
  const { url, options } = plays[0];
  assert.equal(url, f.rows[0].url);
  options.onSourceOutcome(url, { kind: "played", width: 1920, height: 1080 });
  return { list, options, review: () => options.continuity.reviewLower?.(url, 1080) ?? null };
}

test("a live episode inside an ordinary series never offers a timed lower-resolution restart", async () => {
  const { options, review } = await playStallingEpisode({ isLive: true });
  assert.equal(options.live, true);
  assert.equal(review(), null);
});

test("a stream priority edit retires an outstanding lower-resolution review without a provider removal", async () => {
  const { addonOrder } = await import("./addonOrder.ts");
  const { list, review } = await playStallingEpisode();
  const offer = review();
  assert.equal(offer?.resolution, 720);
  const order = addonOrder(list, "stream");
  assert.ok(order.save([list[2], list[1]]));
  try {
    assert.equal(order.current(), false);
    offer.play(111);
    assert.equal(plays.length, 1, "a retired offer cannot start a second player");
    assert.equal(offer.current(), false);
    assert.equal(review(), null);
  } finally {
    addonOrder(list, "stream").save(null);
  }
});

const sameFile = variant => ({
  name: "[RD+] 1080p", title: "Example S01E02 WEB-DL", description: "English AAC",
  behaviorHints: { filename: "Example.S01E02.1080p.mp4", bingeGroup: "release" },
  infoHash: "a1".repeat(20), fileIdx: 0, url: "https://media.invalid/" + variant + ".mp4",
});
async function alternativesFixture() {
  const f = setup([providers[0], providers.at(-1), addon("mirror", ["stream"]), addon("extra", ["stream"])]);
  f.answers.first = { ...title, videos: [episode] };
  f.rows = [sameFile("primary")];
  f.extraRows = new Map([["mirror", [{ ...sameFile("other"), infoHash: "A1".repeat(20) }]],
    ["extra", [sameFile("another")]]]);
  await f.open();
  await press(control("toggle-sources"));
  return f;
}

test("the same episode file offers each provider's original row and leaves Watch, focus and requests alone", async () => {
  const f = await alternativesFixture();
  const requested = [...f.requests];
  assert.deepEqual(requested.filter(path => path.includes("/stream/")).sort(),
    ["extra", "mirror", "sources"].map(id => id + "/stream/series/tt9:1:2.json"));
  const more = control("source-alternatives");
  assert.ok(more);
  const panel = document.getElementById(more.getAttribute("aria-controls"));
  assert.equal(panel.hidden, true);
  assert.equal(more.getAttribute("aria-expanded"), "false");
  const rows = () => [...host.querySelectorAll('[data-action="play-stream"]')];
  assert.deepEqual(rows().map(r => r.disabled), [false, true, true]);
  assert.doesNotMatch(more.outerHTML ?? more.textContent, /media\.invalid|manifest\.json|(?:a1){20}/i);
  await press(rows()[1]);
  more.focus();
  await press(more);
  assert.equal(document.activeElement, more);
  assert.equal(panel.hidden, false);
  assert.equal(more.getAttribute("aria-expanded"), "true");
  assert.deepEqual(rows().map(r => r.disabled), [false, false, false]);
  assert.equal(plays.length, 0);
  const expected = new Map([["sources", "primary"], ["mirror", "other"], ["extra", "another"]]);
  for (const row of rows()) {
    const name = new URL(row.dataset.base).hostname.split(".")[0];
    assert.ok(row.getAttribute("aria-label").includes(name));
    await press(row);
    const selected = plays.at(-1);
    assert.equal(selected.url, sameFile(expected.get(name)).url);
    assert.equal(selected.options.item.resumeId, episode.id);
    expected.delete(name);
  }
  assert.equal(expected.size, 0);
  await press(more);
  assert.equal(panel.hidden, true);
  await press(rows()[1]);
  assert.equal(plays.length, 3);
  await press(control("play-best"));
  assert.equal(plays.at(-1).url, plays[0].url);
  assert.deepEqual(f.requests, requested);
});

test("a narrowed list, a detached control and a changed account cannot reopen a previous alternative", async () => {
  const f = await alternativesFixture();
  const requested = [...f.requests];
  const more = control("source-alternatives");
  await press(more);
  const other = document.getElementById(more.getAttribute("aria-controls")).querySelector("button");
  const query = host.querySelector(".source-query");
  query.value = "mirror"; query.dispatchEvent({ type: "input" });
  assert.equal(control("source-alternatives"), null);
  await press(other);
  await press(more);
  assert.equal(plays.length, 0);
  await press(control("play-stream"));
  assert.equal(plays[0].url, sameFile("other").url);
  query.value = ""; query.dispatchEvent({ type: "input" });
  const fresh = control("source-alternatives");
  await press(fresh);
  const alternative = document.getElementById(fresh.getAttribute("aria-controls")).querySelector("button");
  f.account++;
  await press(alternative);
  await press(fresh);
  assert.equal(plays.length, 1);
  assert.equal(control("source-alternatives"), null);
  assert.deepEqual(f.requests, requested);
});

test("a changed add-on order retires an expanded alternative before playback and requires a fresh choice", async () => {
  const { addonOrder } = await import("./addonOrder.ts");
  const f = await alternativesFixture();
  const requested = [...f.requests];
  const more = control("source-alternatives");
  await press(more);
  const previous = document.getElementById(more.getAttribute("aria-controls")).querySelector("button");
  const order = addonOrder(f.list, "stream");
  assert.ok(order.save([...f.list].reverse()));
  try {
    assert.equal(order.current(), false);
    await press(previous);
    assert.equal(plays.length, 0);
    assert.equal(host.contains(previous), false);
    assert.equal(control("source-alternatives"), null);
    await press(previous);
    assert.equal(plays.length, 0);
    const fresh = [...host.querySelectorAll('[data-action="play-stream"]')]
      .find(row => row.dataset.base === previous.dataset.base && row.dataset.index === previous.dataset.index);
    assert.ok(fresh);
    await press(fresh);
    assert.equal(plays.length, 1);
    assert.equal(plays[0].url, sameFile("other").url);
    assert.deepEqual(f.requests, requested);
  } finally { addonOrder(f.list, "stream").save(null); }
});

test("episode bars share one read per season render and follow the current profile", async () => {
  const f = setup();
  const key = "vortx.web.cw.v1";
  const { getItem } = localStorage;
  const { addProfile, setActiveProfile, deleteProfile } = await import("./profiles.ts");
  const root = document.documentElement;
  const style = root.style;
  const owner = activeProfile().id;
  const before = saved.get(key);
  const row = { ...title, resumeId: "imdb:tt9:1:2", position: 30, duration: 120, updatedAt: 8 };
  let other, reads = 0;
  localStorage.getItem = k => {
    if (k === key) ++reads;
    return getItem(k);
  };
  async function render(count) {
    closeDetail();
    f.answers.first = { ...title, videos: Array.from({ length: count }, (_, i) => ({
      ...episode, id: "tt9:1:" + (i + 1), episode: i + 1,
    })) };
    reads = 0;
    await f.open("#/detail/series/tt9");
    const buttons = host.querySelectorAll(".episode");
    assert.equal(buttons.length, count);
    return Array.from(buttons, button => button.querySelector(".cw-progress")?.innerHTML ?? "");
  }
  try {
    saved.set(key, JSON.stringify([row]));
    const short = await render(2);
    assert.match(short[1], /width:25%/);
    const shortReads = reads;
    saved.set(key, JSON.stringify([{ ...row, position: 90 }]));
    const long = await render(24);
    assert.equal(reads, shortReads);
    assert.equal(long.filter(Boolean).length, 1);
    assert.match(long[1], /width:75%/);
    root.style = { setProperty() {}, removeProperty() {} };
    other = addProfile("Viewer", "B").id;
    assert.equal(activeProfile().id, other);
    assert.deepEqual(await render(2), ["", ""]);
    setActiveProfile(owner);
    assert.match((await render(2))[1], /width:75%/);
    saved.delete(key);
    assert.deepEqual(await render(2), ["", ""]);
  } finally {
    localStorage.getItem = getItem;
    if (other) {
      setActiveProfile(owner);
      deleteProfile(other);
    }
    root.style = style;
    if (before === undefined) saved.delete(key);
    else saved.set(key, before);
  }
});

test("season chart uses this series' saved completions, never enlists another provider and retires with its grant", async () => {
  const f = setup();
  activeProfile();
  const before = new Map(saved);
  f.answers.first = { ...title, videos: [1, 2].map(n => ({
    id: "tt9:1:" + n, season: 1, episode: n, rating: n === 1 ? 7.1 : 9.2,
  })) };
  try {
    await f.open("#/detail/series/tt9");
    store.recordProgress({ ...title, resumeId: "tt9:1:1" }, 95, 100);
    store.recordProgress({ ...title, resumeId: "tt9:1:2" }, 94, 100);
    await press(control("season-chart"));
    const chart = host.querySelector(".episode-chart");
    assert.match(chart.textContent, /1 of 2 watched/);
    assert.match(chart.textContent, /7\.1/);
    assert.doesNotMatch(chart.innerHTML, /9\.2/);
    const button = control("chart-jump");
    permit([]);
    await press(button);
    assert.equal(host.querySelector(".episode-chart"), null);
    assert.deepEqual(f.requests, ["first/meta/series/tt9.json"]);
    assert.deepEqual(plays, []);
    permit(f.list);
    activeProfile().kids = true;
    await f.open("#/detail/series/tt9");
    assert.equal(control("season-chart"), null);
    await press(button);
    assert.equal(host.querySelector(".episode-chart"), null);
    assert.deepEqual(plays, []);
  } finally {
    saved.clear();
    for (const [key, value] of before) saved.set(key, value);
  }
});

for (const [id, conflicts, safe] of [
  ["tt9", [
    { id: "Alpha", season: 1, episode: 1 }, { id: "alpha", season: 1, episode: 2 },
    { id: "Beta", season: 1, episode: 3 }, { id: "beta", episode: 3 },
    { id: "Gamma", season: 1, episode: 4 }, { id: "gamma", season: 10, episode: 1, live: true },
    { id: "IMDB:tt9", season: 1, episode: 5 }, { id: "tt9:1:8", season: 1, episode: 6 },
    { id: "tt8:1:7", season: 1, episode: 7 },
  ], "opaque"],
  ["kitsu:2", [
    { id: "kitsu:2:4", season: 1, episode: 5 }, { id: "kitsu:3:7", season: 1, episode: 7 },
  ], "kitsu:2:8"],
  ["tvdb:123", [
    { id: "tvdb:123:1:4", season: 1, episode: 5 }, { id: "tvdb:456:1:6", season: 1, episode: 6 },
    { id: "tvdb:456:7", season: 1, episode: 7 },
  ], "tvdb:123:1:8"],
  ["custom:show", [
    { id: "custom:show:1:4", season: 1, episode: 5 }, { id: "custom:show:4", season: 1, episode: 6 },
    { id: "CUSTOM:SHOW:2:7", season: 1, episode: 7 },
  ], "custom:show:1:8"],
]) {
  test("season chart rejects shared finish keys and mismatched episode addresses for " + id, async () => {
    const f = setup();
    activeProfile();
    const savedBefore = new Map(saved);
    const meta = { ...title, id, videos: [
      ...conflicts.map(row => ({ ...row, rating: 9.2, title: "Ambiguous reveal" })),
      { id: safe, season: 1, episode: 8, rating: 7.3 },
    ] };
    try {
      f.answers.first = meta;
      await openDetail(host, f.list, "series", id, null);
      for (const video of meta.videos) {
        if (video.id === "alpha" || video.id === "beta" || video.id === "gamma") continue;
        store.recordProgress({ ...meta, resumeId: video.id }, 95, 100);
      }
      await press(control("season-chart"));
      const chart = host.querySelector(".episode-chart");
      assert.doesNotMatch(chart.innerHTML, /9\.2|92%/);
      assert.match(chart.textContent, /1 of 1 watched/);
      assert.match(chart.textContent, /7\.3/);
      await press(control("chart-jump"));
      assert.equal(document.activeElement.dataset.videoId, safe);
      assert.doesNotMatch(host.innerHTML, /Ambiguous reveal|9\.2/);
      assert.equal(f.requests.length, 1);
      assert.deepEqual(plays, []);
    } finally {
      saved.clear();
      for (const [key, value] of savedBefore) saved.set(key, value);
    }
  });
}

test("season chart rechecks saved completions when a covering trailer closes", async () => {
  const f = setup();
  f.answers.first = { ...title, videos: [{ id: "covered", season: 1, episode: 1, rating: 9.9 }] };
  await f.open("#/detail/series/tt9");
  const key = "vortx.web.cw.removed.v1", before = saved.get(key);
  try {
    store.recordProgress({ ...title, resumeId: "covered" }, 95, 100);
    await press(control("season-chart"));
    const chart = host.querySelector(".episode-chart");
    assert.match(chart.innerHTML, /9\.9/);
    const trailer = document.createElement("div");
    trailer.className = "trailer-overlay";
    trailer.innerHTML = '<button data-action="close-trailer">Close</button>';
    host.querySelector(".detail").appendChild(trailer);
    saved.delete(key);
    await press(control("close-trailer"));
    assert.ok(host.contains(chart));
    assert.doesNotMatch(chart.innerHTML, /9\.9|99%/);
    assert.match(chart.textContent, /0 of 1 watched/);
    assert.deepEqual(plays, []);
  } finally {
    if (before === undefined) saved.delete(key);
    else saved.set(key, before);
  }
});
