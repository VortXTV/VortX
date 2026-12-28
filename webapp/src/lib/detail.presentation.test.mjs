import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, keydown } from "./fixtures/fakeDom.mjs";

const player = "export const play=()=>{throw Error('unexpected play')},currentPlayToken=()=>0,setSkipSegments=()=>{},close=()=>{},isPlayerOpen=()=>false,dismissPlayerSurface=()=>false;";
registerHooks({ resolve(spec, ctx, next) {
  const mock = ctx.parentURL?.includes("/views/detail.ts") ? {
    "../lib/player": player, "../lib/nativePlayer": "export const playNative=()=>{}, releaseNative=()=>{};",
    "../lib/trailer": "export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>'en';",
    "../lib/skip": "export const fetchSkipSegments=async()=>[];",
  }[spec] : ctx.parentURL?.includes("/lib/tvnav.ts") ? {
    "./player": player, "./playerControls": "export const hidePlayerControls=()=>false;",
  }[spec] : null;
  return mock ? { url: "data:text/javascript," + encodeURIComponent(mock), shortCircuit: true } : next(spec, ctx);
} });

const tick = () => new Promise(resolve => setImmediate(resolve));
const ada = { name: "Ada Grace", imdb_id: "nm321" };
const synopsis = "An ordinary story. ".repeat(23) + "The final line & more.";
const episode = (n, extra = {}) => ({ id: "tt1:1:" + n, season: 1, episode: n, title: "Number " + n,
  overview: "The secret " + n + ". " + synopsis, guest_stars: [{ ...ada, character: "Guest " + n }], rating: 7.2, ...extra });
const series = { type: "series", id: "tt1", name: "A series", description: synopsis, imdbRating: "9.1",
  cast: [{ ...ada, character: "Lead" }], videos: [episode(1), episode(2)] };
const film = { type: "movie", id: "tt1", name: "A film", description: synopsis, cast: [ada] };

async function setup(t, seed = series, { rows = [], tv = false, desktop = false, kids = false } = {}) {
  const f = await fresh();
  globalThis.HTMLElement = globalThis.HTMLButtonElement = class {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.documentElement.classList.toggle("tv", tv);
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  const host = document.body.appendChild(document.createElement("main"));
  host.id = "detail-host";
  host.classList.add("active");
  const { type } = seed;
  f.local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "one", name: "One", avatar: "A", look: {}, kids },
    { id: "two", name: "Two", avatar: "B", look: {} }]));
  f.local.setItem("vortx.web.activeProfile.v1", "one");
  const provider = { transportUrl: "https://catalog.invalid/manifest.json", manifest: {
    id: "synthetic", resources: ["meta", "catalog"], types: [type],
    catalogs: [{ id: "items", type, name: "Titles", extraSupported: ["genre"] }],
  } };
  f.local.setItem("vortx.web.addons.v1", JSON.stringify([provider.transportUrl]));
  f.vault.startSessionAuthority();
  if (desktop) globalThis.__TAURI__ = { core: { invoke: () => assert.fail("unexpected native command") } };
  const detail = await import("../views/detail.ts" + f.query);
  const store = await import("./store.ts" + f.query);
  const { controllerNavigate } = await import("./tvnav.ts" + f.query);
  const { hiddenRecommendations } = await import("./hiddenRecommendations.ts" + f.query);
  const { activeProfile } = await import("./profiles.ts" + f.query);
  const requests = [];
  globalThis.fetch = async url => {
    const path = new URL(url).pathname;
    requests.push(path);
    if (path.includes("/catalog/")) return Response.json({ metas: rows });
    if (path.includes("/meta/")) return Response.json({ meta: path.endsWith("/tt1.json") ? seed :
      rows.find(row => path.endsWith("/" + row.id + ".json")) });
    throw Error("unexpected lookup");
  };
  t.after(() => { detail.closeDetail(); delete globalThis.__TAURI__; });
  host.addEventListener("click", event => void detail.handleDetailClick(event.target));
  const open = async (n = 0, id = "tt1") => {
    location.hash = n ? "#/watch/" + type + "/" + id + "?s=1&e=" + n : "#/detail/" + type + "/" + id;
    await detail.openDetail(host, [provider], type, id, n ? { season: 1, episode: n, startSeconds: null } : null);
    await tick();
  };
  const all = selector => Array.from(host.querySelectorAll(selector));
  const find = selector => host.querySelector(selector);
  const action = (name, extra = "") => find('[data-action="' + name + '"]' + extra);
  const press = async (name, extra) => {
    const node = action(name, extra);
    assert.ok(node, name + " " + (extra ?? ""));
    node.focus(); node.click();
    await tick();
  };
  const finish = n => store.recordProgress({ ...seed, resumeId: "tt1:1:" + n }, 98, 100);
  return { ...f, host, open, action, press, find, all, requests, finish, activeProfile, hiddenRecommendations, handle: detail.handleDetailClick,
    back: () => controllerNavigate("back"), storage: key => window.dispatchEvent(Object.assign(new Event("storage"), { key })) };
}

for (const device of ["narrow browser", "TV", "desktop"]) test(device + " expands a long synopsis, keeps focus and separates title and episode ratings", async t => {
  const f = await setup(t, series, { tv: device === "TV", desktop: device === "desktop" });
  await f.open();
  assert.equal(f.action("detail-synopsis")?.getAttribute("aria-expanded"), "false");
  assert.doesNotMatch(f.host.textContent, /The final line/);
  await f.press("detail-synopsis");
  assert.ok(f.host.textContent.includes(synopsis));
  assert.equal(f.action("detail-synopsis").getAttribute("aria-expanded"), "true");
  assert.equal(document.activeElement, f.action("detail-synopsis"));
  if (device === "TV") assert.ok(f.back());
  else f.action("detail-synopsis").dispatchEvent(keydown("Escape"));
  assert.equal(f.action("detail-synopsis").getAttribute("aria-expanded"), "false");
  await f.open(1);
  assert.match(f.find(".episode-caption").textContent, /7\.2/);
  assert.doesNotMatch(f.find(".episode-caption").textContent, /9\.1/);
  assert.match(f.host.textContent, /Guest 1/);
  await f.press("detail-synopsis");
  assert.ok(f.host.textContent.includes(synopsis));
  assert.equal(f.requests.length, 2);
});

test("an episode that denies access cannot supply a guest link even after it was watched", async t => {
  const f = await setup(t, { ...series, cast: [ada],
    videos: [episode(1, { hidden: true }), episode(2, { restricted: true }),
      episode(3, { behaviorHints: { hidden: true } }), episode(4)] }, { tv: true });
  for (let n = 1; n <= 4; n++) f.finish(n);
  await f.open();
  await f.press("detail-person");
  assert.match(f.host.textContent, /Guest 4/);
  assert.doesNotMatch(f.host.textContent, /Guest [123]/);
  assert.equal(f.all('[data-action="detail-appearance"]').length, 1);
});

test("verified performers retain all roles, namesakes stay separate and the remote jumps only to readable appearances", async t => {
  const f = await setup(t, { ...series, cast: [{ ...ada, character: "Pilot" },
    { ...ada, roles: [{ character: "Captain" }, { character: "Narrator" }, { character: "Pilot" }] },
    { name: ada.name, imdb_id: "nm322", character: "Lookalike" }, "Plain Name", "Another Name", "More Names", "Last Name"],
    videos: [episode(1), episode(2), episode(3, { guest_stars: [{ name: ada.name, character: "Unverified", url: "https://bad.invalid" }] })] }, { tv: true });
  f.finish(1); f.finish(3);
  await f.open();
  await f.press("detail-credits");
  assert.match(f.find(".credits").textContent, /Pilot.*Captain.*Narrator.*Lookalike.*Last Name/s);
  assert.equal(f.find(".credits").textContent.match(/Ada Grace/g).length, 2);
  assert.equal(f.find(".credits").textContent.match(/Pilot/g).length, 1);
  await f.press("detail-person");
  assert.match(f.host.textContent, /Guest 1/);
  assert.doesNotMatch(f.host.innerHTML, /Guest 2|Unverified|nm32|bad\.invalid/);
  assert.equal(f.all('[data-action="detail-appearance"]').length, 1);
  await f.press("detail-appearance");
  assert.equal(document.activeElement.dataset.videoId, "tt1:1:1");
  assert.equal(f.requests.length, 1);
});

test("cast and synopsis covers remain independent across view changes, including covered card previews and hidden cast rails", async t => {
  const f = await setup(t, { ...series, genres: ["Drama"] }, { rows: [{ ...series, id: "tt2", name: "Another", videos: [] }] });
  f.finish(1);
  await f.open();
  assert.ok(f.find("[data-cast-matches]"));
  await f.press("detail-options");
  await f.press("detail-choice", '[data-choice="hideCast"]');
  assert.doesNotMatch(f.host.innerHTML, /Ada Grace|Guest 1|More with this cast/);
  assert.match(f.host.textContent, /An ordinary story/);
  await f.press("detail-choice", '[data-choice="hideText"]');
  assert.doesNotMatch(f.host.innerHTML, /An ordinary story|The secret|Guest 1|Guest 2/);
  await f.press("detail-choice", '[data-choice="hideCast"]');
  assert.match(f.host.textContent, /Ada Grace/);
  assert.doesNotMatch(f.host.innerHTML, /An ordinary story|The secret/);
  await f.open(2);
  assert.match(f.host.textContent, /Guest 2/);
  assert.doesNotMatch(f.host.innerHTML, /The secret/);
  await f.press("detail-synopsis");
  assert.match(f.host.textContent, /The secret 2/);
  await f.press("close-episode");
  assert.doesNotMatch(f.host.innerHTML, /The secret|An ordinary story|Guest 2/);
  const key = [...f.local.values.keys()].find(k => k.startsWith("vortx.web.detail-view."));
  assert.ok(key);
  assert.doesNotMatch(f.local.getItem(key), /tt1|Ada|secret|invalid/);
});

test("original artwork, explicit currency and section moves are local to this viewer and use only on-screen art", async t => {
  const f = await setup(t, { ...film, budget: 9000, budget_currency: "EUR", revenue: { amount: 24000, currency: "USD" },
    original_language: "fr", logo: "https://art.invalid/default.png", images: { logos: [
      { iso_639_1: "de", url: "https://art.invalid/wrong.png" }, { iso_639_1: "fr", url: "https://art.invalid/original.png" },
    ] } }, { tv: true });
  await f.open();
  assert.match(f.host.textContent, /Budget.*EUR.*9,000.*Revenue.*USD.*24,000/s);
  assert.doesNotMatch(f.host.innerHTML, /wrong\.png|original\.png/);
  await f.press("detail-options");
  const button = f.action("detail-choice", '[data-choice="originalArt"]');
  const repeat = keydown("Enter", { repeat: true });
  button.dispatchEvent(repeat);
  assert.ok(repeat.defaultPrevented);
  await f.press("detail-choice", '[data-choice="originalArt"]');
  assert.equal(f.find(".detail-logo").getAttribute("src"), "https://art.invalid/original.png");
  await f.press("detail-move", '[data-section="credits"][data-step="-1"]');
  assert.ok(f.host.innerHTML.indexOf('class="credits"') < f.host.innerHTML.indexOf('class="desc '));
  assert.equal(document.activeElement.dataset.section, "credits");
  assert.ok(f.back());
  assert.equal(document.activeElement, f.action("detail-options"));
  await f.open();
  assert.match(f.host.innerHTML, /original\.png/);
  assert.doesNotMatch(f.host.innerHTML, /default\.png|wrong\.png/);
  assert.ok(f.host.innerHTML.indexOf('class="credits"') < f.host.innerHTML.indexOf('class="desc '));
  const { setActiveProfile } = await import("./profiles.ts" + f.query);
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  setActiveProfile("two");
  await f.open();
  assert.match(f.host.innerHTML, /default\.png/);
  assert.ok(f.host.innerHTML.indexOf('class="credits"') > f.host.innerHTML.indexOf('class="desc '));
});

test("the last related page respects hidden aliases and raw vetoes outside the initial group, including after a redraw", async t => {
  const movie = i => ({ type: "movie", id: "tt" + i, name: "Choice " + i });
  const rows = Array.from({ length: 43 }, (_, i) => movie(100 + i));
  rows[42].id = "tmdb:142";
  rows.push({ ...movie(141), restricted: true }, { ...rows[42], behaviorHints: { defaultVideoId: "tt999" } });
  const f = await setup(t, { ...film, genres: ["Drama"] }, { rows, tv: true });
  assert.ok(f.hiddenRecommendations().read().hide(movie(999)));
  await f.open();
  const cards = () => f.all("[data-similar] [data-dismiss-pick]");
  assert.equal(cards().length, 18);
  await f.press("related-page", '[data-step="1"]');
  assert.equal(cards().length, 18);
  await f.press("related-page", '[data-step="1"]');
  assert.equal(cards().length, 5);
  assert.doesNotMatch(f.find("[data-similar]").innerHTML, /Choice 14[12]/);
  assert.equal(document.activeElement.dataset.step, "-1");
  cards()[0].click();
  assert.equal(cards().length, 4);
  f.find("[data-undo-pick]").click();
  assert.equal(cards().length, 5);
  await f.press("related-page", '[data-step="-1"]');
  assert.equal(cards().length, 18);
  assert.equal(f.requests.length, 2);
});

test("no artwork guesses, unknown money, private links or forged appearance controls", async t => {
  const f = await setup(t, { ...film, budget: 300, revenue: 700, revenueCurrency: "ZZZ", logo: "https://art.invalid/default.png",
    originalLanguage: "de", images: { logos: [{ language: "de", url: "https://other.invalid/wrong.png" },
      { language: "de", url: "https://art.invalid/token.png?auth=bad" }, { language: "en", url: "https://art.invalid/wrong.png" }] },
    guestStars: [{ name: "Visiting Actor", role: "Visitor", id: "https://bad.invalid", url: "https://bad.invalid" }] });
  await f.open();
  assert.match(f.host.textContent, /Visiting Actor.*Visitor/);
  await f.press("detail-options");
  assert.equal(f.action("detail-choice", '[data-choice="originalArt"]'), null);
  assert.equal(f.action("detail-person"), null);
  assert.doesNotMatch(f.host.innerHTML, /wrong\.png|auth=|bad\.invalid|Budget|Revenue/);
});

test("a title rating uses the admitted scale, and episode guest links return to matching cards without a new request", async t => {
  const f = await setup(t, { ...series, imdbRating: undefined, vote_average: 8.45 });
  f.finish(1);
  await f.open();
  assert.match(f.find(".meta-row")?.textContent ?? "", /8\.4|8\.5/);
  await f.open(2);
  await f.press("detail-person");
  assert.match(f.host.textContent, /Guest 1/);
  await f.press("detail-appearance");
  assert.equal(document.activeElement.dataset.videoId, "tt1:1:1");
  assert.equal(f.requests.length, 2);
});

test("conflicting identifiers cannot link ambiguous credits to a finished episode", async t => {
  const f = await setup(t, { ...series, cast: [{ ...ada, tmdb_id: 10, character: "The captain" },
    { ...ada, tmdb_id: 11, character: "The admiral" }] });
  f.finish(1);
  await f.open();
  assert.match(f.host.textContent, /The captain.*The admiral/s);
  assert.equal(f.all('[data-action="detail-person"]').length, 0);
  assert.equal(f.all('[data-action="detail-appearance"]').length, 0);
});

test("a verified movie credit opens only the admitted cast rail, with the exact filter and no lookup", async t => {
  const f = await setup(t, { ...film, genres: ["Drama"], cast: [ada, "Second Friend"] }, { rows: [
    { ...film, id: "tt200", name: "The first" }, { ...film, id: "tt201", name: "The second", cast: ["Second Friend"] },
  ] });
  await f.open();
  assert.equal(f.all("[data-cast-target]").length, 2);
  await f.press("detail-person");
  await f.press("detail-cast");
  assert.equal(f.all("[data-cast-target]").length, 1);
  assert.match(f.find("[data-cast-target]").textContent, /The first/);
  assert.equal(document.activeElement.getAttribute("aria-pressed"), "true");
  assert.equal(f.requests.length, 2);
});

test("removing progress withdraws an open appearance, and stale controls cannot reselect it", async t => {
  const f = await setup(t);
  f.finish(1);
  await f.open();
  await f.press("detail-person");
  const old = f.action("detail-appearance");
  assert.ok(old);
  const key = "vortx.web.cw.removed.v1";
  f.local.removeItem(key);
  f.storage(key);
  assert.doesNotMatch(f.host.innerHTML, /Guest 1/);
  old.click();
  assert.equal(f.action("detail-appearance"), null);
  assert.equal(f.requests.length, 1);
});

test("a stale detail revision and a quota failure cannot overwrite the viewer's spoiler settings", async t => {
  const f = await setup(t);
  await f.open();
  await f.press("detail-options");
  f.local.fault = (op, key) => {
    if (op === "before-set" && key.startsWith("vortx.web.detail-view.")) throw new Error("Storage full");
  };
  await f.press("detail-choice", '[data-choice="hideText"]');
  assert.match(f.host.textContent, /Could not save/);
  f.local.fault = undefined;
  await f.press("detail-choice", '[data-choice="hideText"]');
  const key = [...f.local.values.keys()].find(k => k.startsWith("vortx.web.detail-view."));
  const stale = f.action("detail-choice", '[data-choice="hideCast"]');
  f.local.setItem(key, "malformed");
  stale.click();
  assert.equal(f.local.getItem(key), "malformed");
  f.storage(key);
  assert.doesNotMatch(f.host.innerHTML, /Ada Grace|An ordinary story/);
  await f.press("detail-options");
  await f.press("detail-reset");
  assert.equal(f.local.getItem(key), null);
  assert.match(f.host.textContent, /Ada Grace/);
});

test("the kids view never adds guest identities, options or alternate images", async t => {
  const f = await setup(t, { ...series, guestStars: [{ name: "Extra Visitor" }] }, { kids: true });
  await f.open();
  assert.doesNotMatch(f.host.innerHTML, /Extra Visitor|detail-options|detail-person|Guest 1/);
  await f.open(1);
  assert.doesNotMatch(f.host.innerHTML, /Extra Visitor|detail-options|detail-person|Guest 1/);
});

test("a linked cast filter excludes unproven namesakes on entry, activation and Back until deliberately cleared", async t => {
  const f = await setup(t, { ...film, genres: ["Drama"] }, { rows: [
    { ...film, id: "tt200", name: "Same ID" }, { ...film, id: "tt201", name: "Name alone", cast: [ada.name] },
  ], tv: true });
  await f.open();
  const links = () => f.all("[data-cast-target]");
  assert.equal(links().length, 2);
  const stale = links()[1];
  await f.press("detail-person");
  await f.press("detail-cast");
  assert.deepEqual(links().map(el => el.querySelector("strong").textContent), ["Same ID"]);
  stale.click();
  assert.equal(location.hash, "#/detail/movie/tt1");
  links()[0].click();
  assert.equal(location.hash, "#/detail/movie/tt200");
  await f.open(0, "tt200");
  f.find("[data-cast-return]").click();
  await f.open();
  assert.deepEqual(links().map(el => el.querySelector("strong").textContent), ["Same ID"]);
  assert.equal(document.activeElement, links()[0]);
  f.find("[data-cast-filter]").click();
  assert.equal(links().length, 2);
});

test("a queued toggle from the previous route cannot edit settings", async t => {
  const f = await setup(t);
  await f.open();
  await f.press("detail-options");
  const stale = f.action("detail-choice", '[data-choice="hideCast"]');
  location.hash = "#/detail/series/tt2";
  await f.handle(stale);
  assert.equal([...f.local.values.keys()].some(k => k.startsWith("vortx.web.detail-view.")), false);
});

test("an unreadable detail key keeps both spoilers covered until a successful read", async t => {
  const f = await setup(t);
  f.finish(1);
  await f.open();
  await f.press("detail-options");
  await f.press("detail-choice", '[data-choice="hideCast"]');
  await f.press("detail-choice", '[data-choice="hideText"]');
  const key = [...f.local.values.keys()].find(k => k.startsWith("vortx.web.detail-view."));
  const saved = f.local.getItem(key);
  f.local.fault = (op, name) => { if (op === "get" && name === key) throw new Error("Unavailable"); };
  await f.open();
  assert.doesNotMatch(f.host.innerHTML, /Ada Grace|Guest 1|The secret|An ordinary story/);
  assert.equal(f.action("detail-reveal"), null);
  await f.press("detail-retry");
  assert.doesNotMatch(f.host.innerHTML, /Ada Grace|Guest 1|The secret|An ordinary story/);
  f.local.fault = undefined;
  await f.press("detail-retry");
  assert.equal(f.local.getItem(key), saved);
  assert.equal(f.action("detail-retry"), null);
  assert.doesNotMatch(f.host.innerHTML, /Ada Grace|The secret|An ordinary story/);
  await f.press("detail-reveal");
  assert.match(f.host.textContent, /Ada Grace/);
  assert.equal(f.requests.length, 2);
});

test("an explicit title overview and numeric IMDb score are available without a description", async t => {
  const f = await setup(t, { ...film, description: undefined, overview: synopsis, imdbRating: 8.1 });
  await f.open();
  assert.match(f.find(".meta-row")?.textContent ?? "", /IMDb.*8\.1/);
  await f.press("detail-synopsis");
  assert.ok(f.host.textContent.includes(synopsis));
});

test("a later dual-ID credit joins previously separate rows and preserves every role in billing order", async t => {
  const f = await setup(t, { ...series, cast: [
    { ...ada, character: "One" }, { name: ada.name, tmdb_id: 42, character: "Two" },
    { ...ada, tmdb_id: 42, character: "Three" },
  ] });
  f.finish(1);
  await f.open();
  assert.equal(f.all('[data-action="detail-person"]').length, 1);
  assert.match(f.find(".credits").textContent, /Ada Grace \(One, Two, Three\)/);
  await f.press("detail-person");
  assert.match(f.host.textContent, /Guest 1/);
});

test("a long principal cast does not crowd guests or later supplied roles out of expanded credits", async t => {
  const f = await setup(t, { ...film, cast: [
    { ...ada, roles: Array.from({ length: 36 }, (_, i) => ({ character: "Role " + (i + 1) })) },
    ...Array.from({ length: 65 }, (_, i) => "Performer " + (i + 1)),
  ], guestStars: [{ name: "Guest Artist", character: "Visitor" }] });
  await f.open();
  await f.press("detail-credits");
  assert.match(f.find(".credits").textContent, /Role 36.*Performer 65.*Guest Artist.*Visitor/s);
});

test("a second guest role keeps the principal billing on the same title", async () => {
  const { detailMeta } = await import("./addon.ts");
  const meta = detailMeta({ ...film, cast: [{ ...ada, character: "Guide" }],
    guestStars: [{ ...ada, character: "Pilot" }] }, "movie", "tt1");
  assert.deepEqual(meta.detailCredits.cast, [{ name: ada.name, character: "Guide" }]);
});

test("a malformed age link cannot re-enable the title or its episode previews", async () => {
  const { detailMeta } = await import("./addon.ts");
  const { bindEpisodeCredits, creditsForEpisode } = await import("./detailCredits.ts");
  const { recommendationFacts } = await import("./familyPicker.ts");
  for (const name of [true, 1, undefined, "yes"]) {
    const title = detailMeta({ ...series, links: [{ category: "ageRestricted", name }] }, "series", "tt1");
    assert.equal(recommendationFacts(title, true), null);
    const undated = detailMeta({ ...series, releaseInfo: "Unknown",
      links: [{ category: "ageRestricted", name }] }, "series", "tt1");
    if (typeof name !== "string") assert.equal(undated.hidden, true);
    assert.deepEqual(title.detailCredits.cast, []);
    const video = { ...episode(1), thumbnail: "still", overview: "Hidden story" };
    bindEpisodeCredits(series, [video], undefined, title);
    assert.equal(creditsForEpisode(video), undefined);
    assert.equal(video.id, "tt1:1:1");
    assert.equal(video.thumbnail, undefined);
    assert.equal(video.overview, undefined);
  }
});

test("camel-case guest links retain only their display fields after admission", async () => {
  const { detailMeta } = await import("./addon.ts");
  const raw = { ...film, links: ["guestStars", "GuestStar"].map((category, i) =>
    ({ category, name: "New Visitor " + i, url: "https://private.invalid/from-link", id: "nm76543" })) };
  const admitted = detailMeta(raw, "movie", "tt1");
  assert.equal(admitted.links.length, 0);
  assert.doesNotMatch(JSON.stringify(admitted), /private\.invalid|nm76543/);
});

test("display labels expand the decoded synopsis and keep original cast routes", async t => {
  const meta = { ...film, genres: ["Drama"], description: "One &amp;amp; Two&lt;br&gt;" + "Caf&eacute; ".repeat(40),
    cast: [{ ...ada, character: "Sister &amp; Friend" }], director: ["Ren&eacute; West", "token&#61;synthetic"] };
  const f = await setup(t, meta, { rows: [
    { ...film, id: "tt200", name: "West &amp; East" }, { ...film, id: "tt201", name: "token&#61;synthetic" },
  ] });
  await f.open();
  assert.equal(f.find(".desc").textContent, "One & Two\n" + "Café ".repeat(40));
  assert.equal(f.action("detail-synopsis"), null);
  assert.match(f.find(".credits").textContent, /Sister & Friend/);
  assert.match(f.find(".credits").textContent, /René West/);
  assert.doesNotMatch(f.find(".credits").textContent, /synthetic/);
  assert.equal(f.all("[data-cast-target]").length, 1);
  assert.match(f.find("[data-cast-target]").textContent, /West & East/);
  assert.equal(meta.cast[0].character, "Sister &amp; Friend");
});

test("display labels preserve the complete reader text across long entity boundaries", async t => {
  const head = "x".repeat(8189);
  const tail = "📺".repeat(900) + " END";
  const f = await setup(t, { ...film, description: head + "&amp;lt;br&amp;gt;🌙" + tail });
  await f.open();
  assert.doesNotMatch(f.find(".desc").textContent, /END/);
  await f.press("detail-synopsis");
  assert.equal(f.find(".desc").textContent.length, (head + "\n🌙" + tail).length);
  assert.ok(f.find(".desc").textContent.endsWith("\n🌙" + tail));
});
