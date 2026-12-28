import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { test } from "node:test";
import { fresh } from "./auth-adoption.fixtures.mjs";
import { createFakeDom } from "./fixtures/fakeDom.mjs";

// Exercise the real channel route, metadata, source ranking and viewer choice. Only the film sink is replaced.
const player = `
  let token=0;
  export const currentPlayToken=()=>token, isPlayerOpen=()=>!!globalThis.recordingPlay,
    play=async(url,title,options)=>{ token++; globalThis.recordingPlay={url,options}; },
    close=()=>{ token++; globalThis.recordingPlay=undefined; },
    dismissPlayerSurface=()=>false, setSkipSegments=()=>{};`;
registerHooks({ resolve(name, context, next) {
  if (name.endsWith(".css")) return { url: "data:text/javascript,", shortCircuit: true };
  if (name === "../lib/player" && context.parentURL?.includes("/views/detail.ts"))
    return { url: "data:text/javascript," + encodeURIComponent(player), shortCircuit: true };
  return next(name, context);
} });
const settle = () => new Promise(resolve => setImmediate(resolve));

test("Channels to Detail keeps ordinary Play and carries recording vetoes with and without a guide read", async t => {
  const { local, query } = await fresh();
  const transportUrl = "https://guide.example/manifest.json", channel = { id: "news", type: "tv", name: "News" };
  const source = { url: "https://media.example/live/news.m3u8", name: "720p English" };
  local.setItem("vortx.web.profiles.v1", JSON.stringify([{ id: "viewer", name: "Viewer", look: {} }]));
  local.setItem("vortx.web.activeProfile.v1", "viewer");
  local.setItem("vortx.web.addons.v1", JSON.stringify([transportUrl]));
  globalThis.HTMLElement = class extends EventTarget {};
  globalThis.document = createFakeDom({ Base: HTMLElement }).document;
  document.querySelector = selector => document.documentElement.querySelector(selector);
  document.querySelectorAll = selector => document.documentElement.querySelectorAll(selector);
  document.documentElement.style = { setProperty() {}, removeProperty() {} };
  Object.assign(window, { localStorage: local, setInterval: () => 1, clearInterval() {} });
  Object.assign(location, { href: "https://app.example/#/live", origin: "https://app.example" });
  globalThis.CSS = { escape: String };
  globalThis.indexedDB = {};
  globalThis.requestAnimationFrame = () => 1;
  const main = document.body.appendChild(document.createElement("main"));
  const detail = document.body.appendChild(document.createElement("div"));
  detail.className = "active";
  const { renderLive, loadLive, liveChannelLookup } = await import("../views/live.ts" + query);
  const { openDetail, closeDetail, handleDetailClick } = await import("../views/detail.ts" + query);
  const { loadAddon } = await import("./addon.ts" + query);
  const action = name => detail.querySelector('[data-action="' + name + '"]');
  for (const kind of ["allowed", "manifestHeader", "catalogResource", "metaResource", "streamResource", "duplicateResource",
    "catalogBody", "catalogHeader", "catalogDuplicate", "catalogDuplicateField", "metaBody", "metaHeader", "metaRow",
    "metaDuplicateField", "streamBody", "streamHeader", "streamRow", "streamDuplicate", "streamAlias", "streamDuplicateField", "otherChannel", "otherResource", "otherStream",
    "guideHeader", "guideBody", "guideDuplicateField"]) {
    await t.test(kind, async () => {
      const resources = ["catalog", "meta", "stream"].map(name =>
        kind === name + "Resource" ? { name, permissions: { allowRecording: false } } : name);
      if (kind === "duplicateResource") resources.push({ name: "stream", allowRecording: false });
      if (kind === "otherResource") resources.push({ name: "stream", types: ["movie"], allowRecording: false });
      let guideRead = false;
      const manifest = { id: "station", name: "Station", version: "1.0.0", resources, types: ["tv"], catalogs: [{ type: "tv", id: "all" }] };
      globalThis.fetch = async url => {
        assert.equal(new URL(url).hostname, "guide.example");
        const part = url === transportUrl ? "manifest" : new URL(url).pathname.split("/")[1];
        const data = part === "manifest" ? manifest : part === "catalog" ? { metas: [channel] } :
          part === "meta" ? { meta: { ...channel } } : { streams: [{ ...source }] };
        if (kind.startsWith("guide") && part === "meta" && !guideRead) {
          guideRead = true;
          if (kind === "guideHeader") return new Response("", { status: 403, headers: { "X-Allow-Recording": "false" } });
          if (kind === "guideBody") return Response.json({ allowRecording: false });
          return new Response('{"recordable":false,"recordable":true,"meta":' + JSON.stringify(channel) + '}');
        }
        if (kind === "catalogDuplicate" && part === "catalog") data.metas.push({ id: "news", type: "tv", recordable: false });
        if (kind === "otherChannel" && part === "catalog") data.metas.push({ id: "other", type: "tv", recordable: false });
        if (kind === "streamDuplicate" && part === "stream") data.streams.push({ ...source, title: 3, recordable: false });
        if (kind === "streamAlias" && part === "stream") data.streams.push({ url: source.url + "?a=1", title: 3, recordable: false });
        if (kind === "otherStream" && part === "stream") data.streams.push({ url: source.url + ".other", title: 3, recordable: false });
        if (kind === part + "Body") data.permissions = { allowRecording: false };
        if (kind === part + "Row") (data.meta ?? data.streams[0]).recordable = false;
        let body = JSON.stringify(data);
        if (kind === part + "DuplicateField") body = '{"recordable":false,"recordable":true,' + body.slice(1);
        const headers = kind === part + "Header" ? { "X-Allow-Recording": "false" } : {};
        return Object.defineProperty(new Response(body, { headers }), "url", { value: url });
      };
      const addon = await loadAddon(transportUrl);
      location.hash = "#/live";
      renderLive(main, [addon]);
      await loadLive([addon]);
      if (kind.startsWith("guide")) {
        main.querySelector('[data-action="live-view"][data-view="guide"]').click();
        await settle();
        assert.equal(guideRead, true);
      }
      location.hash = main.querySelector('[data-action="live-open"]').getAttribute("href");
      const grant = liveChannelLookup("tv", channel.id);
      await openDetail(detail, [addon], "tv", channel.id, undefined, grant);
      await settle();
      if (!action("play-stream")) await handleDetailClick(action("toggle-sources"));
      await handleDetailClick(action("play-stream"));
      await settle();
      const { url, options } = globalThis.recordingPlay;
      assert.equal(url, source.url, "ordinary viewing stays available");
      const allowed = !!options.liveRecording?.current() && !!options.receiverEligible?.(url);
      closeDetail();
      globalThis.recordingPlay = undefined;
      assert.equal(allowed, kind === "allowed" || kind.startsWith("other"));
    });
  }
  renderLive(main, []);
});

test("a refusal binds before the listing settles in either provider order", async () => {
  const { query } = await fresh();
  const { fetchStreams } = await import("./addon.ts" + query);
  const { recordingDenied } = await import("./liveGuide.ts" + query);
  const source = { url: "https://video.example/one.m3u8", title: "One" };
  const providers = ["first", "second", "last"].map(id => ({
    manifest: { id, name: id, version: "1.0.0", types: ["tv"], resources: ["stream"], catalogs: [] },
    transportUrl: "https://" + id + ".example/manifest.json",
  }));
  for (const order of ["first", "second", "same", "other"]) {
    const replies = {};
    globalThis.fetch = async url => new Promise(ready => { replies[new URL(url).hostname.split(".")[0]] =
      streams => ready(Response.json({ streams })); });
    const shown = [];
    const before = [];
    const pending = fetchStreams(providers, "tv", "news", { current: () => true, onGroup: group => {
      shown.push(...group.streams);
      before.push(recordingDenied(group.streams[0]));
    } });
    await settle();
    const denied = { url: source.url + (order === "other" ? ".other" : "?version=2"), title: 3, recordable: false };
    replies.first(order === "same" ? [source, denied] : order === "first" ? [denied] : [source]);
    await settle();
    replies.second(order === "same" ? [] : order === "first" ? [source] : [denied]);
    await settle();
    assert.equal(shown.length, 1, order);
    assert.equal(before[0], order === "first" || order === "same", order);
    assert.equal(recordingDenied(shown[0]), order !== "other", order);
    replies.last([]);
    await pending;
  }
});
