import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { setMaxListeners } from "node:events";
import { readFileSync } from "node:fs";
import { Storage, seedOwned, session } from "./auth-adoption.fixtures.mjs";
import { createFakeDom, FakeEvent } from "./fixtures/fakeDom.mjs";

// Use the real Home rails, viewer storage, installed metadata/stream clients, ranking and Detail.
// Only the transports and final playback sink are synthetic.
registerHooks({ resolve(name, context, next) {
  if (name.endsWith(".css")) return { url: "data:text/javascript,export{}", shortCircuit: true };
  if (context.parentURL?.includes("/main.ts?")) {
    const stub = {
      "./lib/store": `export * from "${new URL("./store.ts", import.meta.url).href + new URL(context.parentURL).search}";
        export const loadInstalledAddons=async()=>globalThis.installed;`,
      "./lib/account": "export const ensureValidSession=async()=>{}, startAccountSync=()=>{}, subscribe=()=>{};",
      "./lib/episodeAlerts": "export const startEpisodeAlerts=()=>{};",
    }[name];
    if (stub) return { url: "data:text/javascript," + encodeURIComponent(stub), shortCircuit: true };
  }
  if (context.parentURL?.includes("/views/detail.ts?")) {
    const fixture = {
      "../lib/player": `export const play=async(url,title,options)=>globalThis.plays.push({url,title,options});
        export const currentPlayToken=()=>globalThis.plays.length, setSkipSegments=()=>{}, close=()=>{}, isPlayerOpen=()=>false;`,
      "../lib/nativePlayer": "export const playNative=async()=>{}, releaseNative=()=>{};",
      "../lib/trailer": 'export const resolveBackendTrailer=async()=>null, userTrailerLang=()=>"en";',
      "../lib/skip": "export const fetchSkipSegments=async()=>[];",
    }[name];
    if (fixture) return { url: "data:text/javascript," + encodeURIComponent(fixture), shortCircuit: true };
  }
  return next(name, context);
} });

const tick = () => new Promise(resolve => setImmediate(resolve));
const movie = { id: "tt71", type: "movie", name: "River" };
const series = { id: "tt72", type: "series", name: "Seaside", videos: [1, 2, 3].map(episode =>
  ({ id: "tt72:1:" + episode, episode, season: 1, title: "Episode " + episode })) };
const media = { name: "1080p WEB-DL", url: "https://media.invalid/film.mp4" };
let realm = 0;
async function setup(t, meta, resumeId = meta.type === "movie" ? meta.id : "tt72:1:2", split = false, native, localRows, restored,
                     transportUrl = "https://fixture.invalid/manifest.json", alternates = [], otherProviders = []) {
  const query = "?auth-fixture=continue" + ++realm;
  globalThis.HTMLElement = class extends EventTarget {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.body.innerHTML = '<main id="main"></main><div id="detail-host"></div>';
  document.documentElement.classList.toggle("tv", split);
  globalThis.location = { hash: "#/", origin: "https://shell.invalid", href: "https://shell.invalid/#/" };
  globalThis.window = Object.assign(new EventTarget(), { matchMedia: () => ({ matches: false }), setTimeout, clearTimeout });
  setMaxListeners(30, window);
  globalThis.sessionStorage = new Storage();
  const local = globalThis.localStorage = restored ?? new Storage();
  local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "owner", name: "Owner" }, { id: "other", name: "Other" }]));
  local.setItem("vortx.web.activeProfile.v1", "owner");
  const addons = [{ transportUrl, manifest: {
    id: "demo", name: "Example", resources: ["meta", "stream"], types: ["movie", "series"] } }];
  otherProviders.forEach((_, index) => addons.unshift({ transportUrl: "https://other" + index + ".invalid/manifest.json",
    manifest: { id: "other" + index, name: "Other", resources: ["stream"], types: ["movie", "series"] } }));
  alternates.forEach((_, index) => addons.push({ transportUrl: "https://meta" + index + ".invalid/manifest.json",
    manifest: { id: "meta" + index, name: "Metadata", resources: ["meta"], types: ["series"] } }));
  local.setItem("vortx.web.addons.v1", JSON.stringify(addons.map(addon => addon.transportUrl)));
  const f = { meta, streams: [media], requests: [], providers: [], visits: [], plays: globalThis.plays = [], local };
  globalThis.fetch = async (url, options) => {
    const { pathname, hostname } = new URL(url);
    f.requests.push(pathname);
    const secondary = /^meta(\d+)\.invalid$/.exec(hostname);
    if (pathname.includes("/meta/")) return Response.json({ meta: await (secondary ? alternates[+secondary[1]] : f.meta) });
    if (pathname.includes("/stream/")) {
      f.providers.push({ hostname, signal: options.signal });
      const other = /^other(\d+)\.invalid$/.exec(hostname);
      if (other) return Response.json({ streams: await Promise.race([otherProviders[+other[1]],
        new Promise((_, reject) => options.signal.addEventListener("abort", () => reject(options.signal.reason), { once: true }))]) });
      f.cache = options?.cache;
      return Response.json({ streams: await f.streams });
    }
    throw Error("Unexpected transport");
  };
  const vault = await import("./vault.ts" + query);
  if (native) seedOwned(session("test"));
  vault.startSessionAuthority();
  const board = await import("../views/board.ts" + query);
  const detail = await import("../views/detail.ts" + query);
  const store = await import("./store.ts" + query);
  const el = id => document.getElementById(id);
  const host = el("detail-host");
  if (native) {
    const { projectNativeSync, nativeAddonIdentity } = await import("./nativeSyncProjection.ts" + query);
    const { setNativeProfiles } = await import("./profiles.ts" + query);
    const { nativeSync } = JSON.parse(readFileSync(new URL("./fixtures/native-sync-carrier.json", import.meta.url))).websiteAddonGolden;
    const key = native.key ?? resumeId;
    nativeSync.watches.owner = {
      log: { [key]: { resume_at: 100, resume_ms: native.position, watched_at: 0, times_watched: 0, reset_at: 0, removed_at: 0 } },
      contexts: { [key]: { metaId: meta.id, videoId: resumeId, name: meta.name, type: meta.type,
        durationMs: native.duration ?? 0, updatedAt: 100 } },
    };
    const view = projectNativeSync({ nativeSync });
    view.addonsByProfile.owner = addons.map(addon => ({ addon, identity: nativeAddonIdentity(addon.transportUrl) }));
    view.addonOrderByProfile.owner = view.addonsByProfile.owner.map(({ identity }) => identity);
    setNativeProfiles(view.scope, view.profiles.map(p => ({ ...p, look: {}, restricted: false })));
    store.setNativeAccountProjection(view);
    f.projectAddons = rows => {
      const added = rows.map(addon => ({ addon, identity: nativeAddonIdentity(addon.transportUrl) }));
      store.setNativeAccountProjection({ ...view, addonsByProfile: { owner: added },
        addonOrderByProfile: { owner: added.map(item => item.identity) } });
      window.dispatchEvent(new CustomEvent("vortx:addons-changed", { detail: { libraryOnly:false } }));
    };
  } else if (localRows) local.setItem("vortx.web.cw.v1", JSON.stringify(localRows));
  else if (!restored) store.recordProgress({ ...meta, resumeId }, 31.25, 120);
  const order = board.renderBoardShell(el("main"), addons);
  await board.loadBoard(addons, order, visit => {
    f.visits.push(visit);
    location.hash = f.card.getAttribute("href");
    void detail.openDetail(host, addons, meta.type, meta.id, undefined, undefined, f.focused, undefined, visit);
  });
  if (split) {
    el("edit-catalogs")?.setAttribute("aria-expanded", "true");
    el("home-cw-split")?.click();
  }
  const card = restored ? [...el("home-viewing").querySelectorAll("a.poster")].find(node =>
    node.getAttribute("href") === "#/detail/" + meta.type + "/" + meta.id) : el("home-viewing").querySelector("a.poster");
  assert.ok(card);
  t.after(() => { board.disposeFeatured(); detail.closeDetail(); });
  return Object.assign(f, { card, host, detail, store, addons, query, click: async init => {
    const event = new FakeEvent("click", { bubbles: true, button: 0, ...init });
    card.querySelector(".poster-name").dispatchEvent(event);
    await tick();
    return event;
  } });
}

const paired = (signature, route = "first") => ({
  name: "720p WEB-DL", url: "https://media.invalid/" + route + "/Seaside.S01E02.720p.mp4?sig=" + signature,
  behaviorHints: { filename: "Seaside.S01E02.720p.mp4", videoSize: 876543210, bingeGroup: "same-pack" },
});
const better = { ...media, url: "https://media.invalid/Seaside.S01E02.1080p.mp4" };

async function rememberPlay(t, meta, row, language) {
  const f = await setup(t, meta);
  f.streams = [row];
  await f.click();
  assert.equal(f.plays.length, 1);
  const { url, options } = f.plays[0];
  options.continuity.measured(1280, 720);
  options.onSourceOutcome(url, { kind: "played", width: 1280, height: 720 },
    language && { language, current: () => true });
  const source = options.continueSource(url);
  assert.match(source, /^[0-9a-f]{64}:[0-9a-f]{64}(?:(?::[0-9a-f]{64}){4}(?::v[0-9a-f]{64})?|:a[0-9a-f]{64})?(?::h\d{3,4}u?)?$/);
  f.store.recordProgress(options.item, 43, 120, options.continuity.current, source);
  assert.equal(f.store.cwSource(meta.type, meta.id, options.item.resumeId), source);
  return f;
}

const refreshFile = (options, floor = 720, signal = new AbortController().signal) =>
  options.directRecovery.next(floor, signal, () => true);

const namedRow = (series, slot, stem, group = "pack", team = "-Crew") => {
  const name = (stem ?? (series ? "Seaside.S01E02" : "River.2024")) + ".720p.WEB-DL.x264" + team + ".mp4";
  return { name: "[RD+] 720p WEB-DL", description: name + "\nAudio: English",
    url: "https://media.invalid/copy/" + slot + "/" + encodeURIComponent(name),
    behaviorHints: { filename: name, videoSize: 876543210 + slot, bingeGroup: group } };
};

export { tick, movie, series, media, setup, paired, better, rememberPlay, refreshFile, namedRow };
