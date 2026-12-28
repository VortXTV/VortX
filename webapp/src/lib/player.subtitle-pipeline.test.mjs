import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";
import { resolveObjectURL } from "node:buffer";

// The web subtitle pipeline (design S5, task W0): add-on files attach as each one is ready, files that
// are not SRT, WebVTT or ASS add nothing, bytes decode with a fallback, a file over the size bound is
// refused before it is parsed, and the add-on listing keeps a few files per language.

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const stored = new Map([["vortx.web.settings.v1", JSON.stringify({ subtitleLang: "fr", subtitlesMode: "always" })]]);
globalThis.localStorage = {
  getItem: (key) => (stored.has(key) ? stored.get(key) : null),
  setItem: (key, value) => stored.set(key, String(value)),
  removeItem: (key) => stored.delete(key),
  clear: () => stored.clear(),
};

globalThis.document = {
  createElement(tag) {
    assert.equal(tag, "track", "the subtitle pipeline only ever creates track elements");
    // A browser may pick a default track by itself; the pipeline must decide every mode explicitly.
    return { kind: "", srclang: "", label: "", src: "", track: { language: "", label: "", mode: "showing" } };
  },
};

class FakeVideo {
  children = [];
  appendChild(element) {
    this.children.push(element);
    return this.#attached(element);
  }
  insertBefore(element, reference) {
    const at = this.children.indexOf(reference);
    assert.ok(at >= 0, "tracks are only inserted before a track this video already holds");
    this.children.splice(at, 0, element);
    return this.#attached(element);
  }
  #attached(element) {
    element.track.language = element.srclang;
    element.track.label = element.label;
    return element;
  }
  get labels() { return this.children.map((child) => child.label); }
  get modes() { return this.children.map((child) => child.track.mode); }
}

const routes = new Map();
const fetched = [];
globalThis.fetch = async (url, init) => {
  fetched.push(String(url));
  const route = routes.get(String(url));
  assert.ok(route, `unexpected fetch ${url}`);
  return route(init);
};
const ok = (body, headers = {}) => () => new Response(body, { status: 200, headers });
const deferred = () => {
  let resolve;
  const promise = new Promise((done) => { resolve = done; });
  return { promise, resolve };
};
// Track keys use asynchronous Web Crypto. Wait for the pipeline's first menu refresh while the
// slower request stays gated, and capture exactly which track was attached at that refresh.
const waitForReadyTrack = async (video, refreshed, label) => {
  const timeout = setTimeout(() => refreshed.resolve(null), 5_000);
  const labels = await refreshed.promise;
  clearTimeout(timeout);
  assert.deepEqual(labels, [label], "the first subtitle menu refresh contains only the ready file");
  assert.ok(video.children.length === 1, "the ready file attaches while the slow one is still loading");
};
const vttOf = (element) => resolveObjectURL(element.src).text();

const srt = (text) => `1\r\n00:00:01,000 --> 00:00:02,500\r\n${text}\r\n\r\n`;

const player = await import("./player.ts");
const addon = await import("./addon.ts");
const { addSubtitleTracks } = player.__playerTestHooks;

test("each add-on file attaches as soon as it is ready, in list order, so a slow file holds up no other", async () => {
  const gate = deferred();
  routes.set("https://subs.test/slow-en.srt", async () => { await gate.promise; return new Response(srt("Hello")); });
  routes.set("https://subs.test/fast-fr.srt", ok(srt("Bonjour")));
  const video = new FakeVideo();
  let changes = 0;
  const refreshed = deferred();
  const done = addSubtitleTracks(video, [
    { id: "en", lang: "en", url: "https://subs.test/slow-en.srt" },
    { id: "fr", lang: "fr", url: "https://subs.test/fast-fr.srt" },
  ], () => true, () => true, () => { changes += 1; refreshed.resolve(video.labels); });

  try {
    await waitForReadyTrack(video, refreshed, "FR");
    assert.deepEqual(video.labels, ["FR"]);
    assert.deepEqual(video.modes, ["showing"], "the preferred language shows without waiting for the slow file");
    assert.equal(changes, 1, "the subtitle menu refreshes for the track that attached");
  } finally {
    gate.resolve();
    await done;
  }
  assert.deepEqual(video.labels, ["EN", "FR"], "list order is kept whatever order the files arrive in");
  assert.deepEqual(video.modes, ["disabled", "showing"]);
  assert.equal(changes, 2);
});

test("without a preferred-language file the first listed file shows only once every file has settled", async () => {
  const gate = deferred();
  routes.set("https://subs.test/slow-de.srt", async () => { await gate.promise; return new Response(srt("Hallo")); });
  routes.set("https://subs.test/fast-es.srt", ok(srt("Hola")));
  const video = new FakeVideo();
  const refreshed = deferred();
  const done = addSubtitleTracks(video, [
    { id: "de", lang: "de", url: "https://subs.test/slow-de.srt" },
    { id: "es", lang: "es", url: "https://subs.test/fast-es.srt" },
  ], undefined, undefined, () => refreshed.resolve(video.labels));

  try {
    await waitForReadyTrack(video, refreshed, "ES");
    assert.deepEqual(video.modes, ["disabled"], "no fallback is chosen while an earlier listed file may still arrive");
  } finally {
    gate.resolve();
    await done;
  }
  assert.deepEqual(video.labels, ["DE", "ES"]);
  assert.deepEqual(video.modes, ["showing", "disabled"], "the first listed file is the fallback, as before");
});

test("a file that is not SRT, WebVTT or ASS adds no track; an ASS file becomes WebVTT cues", async () => {
  routes.set("https://subs.test/error-page.vtt", ok("<!doctype html><html><body><h1>404 Not Found</h1></body></html>", { "content-type": "text/html" }));
  routes.set("https://subs.test/limit.srt", ok('{"error":"rate limited"}', { "content-type": "application/json" }));
  routes.set("https://subs.test/picture.srt", ok(new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0x0d])));
  routes.set("https://subs.test/empty.srt", ok(""));
  routes.set("https://subs.test/good.srt", ok(srt("Hello")));
  routes.set("https://subs.test/styled.ass", ok([
    "[Script Info]",
    "ScriptType: v4.00+",
    "",
    "[Events]",
    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    "Comment: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,not shown",
    "Dialogue: 0,0:00:01.50,0:00:04.00,Default,,0,0,0,,{\\an8}Hello, there\\Nsecond line",
    "Dialogue: 0,0:01:02.05,0:01:03.10,Default,,0,0,0,,Fish & chips",
  ].join("\r\n")));
  const video = new FakeVideo();
  await addSubtitleTracks(video, [
    { id: "a", lang: "en", url: "https://subs.test/error-page.vtt" },
    { id: "b", lang: "de", url: "https://subs.test/limit.srt" },
    { id: "c", lang: "it", url: "https://subs.test/picture.srt" },
    { id: "d", lang: "nl", url: "https://subs.test/empty.srt" },
    { id: "e", lang: "es", url: "https://subs.test/good.srt" },
    { id: "f", lang: "fr", url: "https://subs.test/styled.ass" },
  ]);

  assert.deepEqual(video.labels, ["ES", "FR"], "only real subtitle files become tracks");
  const ass = await vttOf(video.children[1]);
  assert.match(ass, /^WEBVTT\n/);
  assert.match(ass, /00:00:01\.500 --> 00:00:04\.000\nHello, there\nsecond line\n/);
  assert.match(ass, /00:01:02\.050 --> 00:01:03\.100\nFish &amp; chips\n/);
  assert.doesNotMatch(ass, /not shown|\{\\an8\}/);
});

test("subtitle bytes decode as UTF-8 with a fallback instead of assuming UTF-8", async () => {
  routes.set("https://subs.test/latin1.srt", ok(Buffer.from(srt("Café déjà vu"), "latin1")));
  routes.set("https://subs.test/utf16.srt", ok(Buffer.concat([Buffer.from([0xff, 0xfe]), Buffer.from(srt("Grüße"), "utf16le")])));
  routes.set("https://subs.test/utf8-bom.srt", ok(Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), Buffer.from(srt("Ça va"), "utf8")])));
  const video = new FakeVideo();
  await addSubtitleTracks(video, [
    { id: "a", lang: "fr", url: "https://subs.test/latin1.srt" },
    { id: "b", lang: "de", url: "https://subs.test/utf16.srt" },
    { id: "c", lang: "pt", url: "https://subs.test/utf8-bom.srt" },
  ]);

  assert.equal(video.children.length, 3);
  const [latin1, utf16, utf8] = await Promise.all(video.children.map(vttOf));
  assert.match(latin1, /\nCafé déjà vu\n/);
  assert.match(utf16, /\nGrüße\n/);
  assert.match(utf8, /^WEBVTT\n[\s\S]*\nÇa va\n/);
  for (const text of [latin1, utf16, utf8]) assert.doesNotMatch(text, /�|\u0000|﻿/);
});

test("a fetched file over 8 MiB is refused before it is read in full or parsed", async () => {
  const MiB = 1024 * 1024;
  const padded = (chunks) => {
    const counter = { pulls: 0, cancelled: false };
    const head = new TextEncoder().encode(srt("Hello"));
    const filler = new Uint8Array(MiB).fill(0x61);
    const body = new ReadableStream({
      pull(controller) {
        counter.pulls += 1;
        if (counter.pulls === 1) controller.enqueue(head);
        else if (counter.pulls <= chunks + 1) controller.enqueue(filler);
        else controller.close();
      },
      cancel() { counter.cancelled = true; },
    }, { highWaterMark: 0 });
    return { counter, body };
  };
  const declared = padded(9);
  routes.set("https://subs.test/declared.srt", () =>
    new Response(declared.body, { status: 200, headers: { "content-length": String(9 * MiB + 64) } }));
  const streamed = padded(20);
  routes.set("https://subs.test/streamed.srt", () => new Response(streamed.body, { status: 200 }));
  routes.set("https://subs.test/small.srt", ok(srt("Small")));
  const video = new FakeVideo();
  await addSubtitleTracks(video, [
    { id: "a", lang: "en", url: "https://subs.test/declared.srt" },
    { id: "b", lang: "de", url: "https://subs.test/streamed.srt" },
    { id: "c", lang: "fr", url: "https://subs.test/small.srt" },
  ]);

  assert.deepEqual(video.labels, ["FR"], "both oversized files are refused");
  assert.equal(declared.counter.pulls, 0, "a declared size over the bound is refused without reading the body");
  assert.ok(streamed.counter.pulls <= 10, `reading stops at the bound (read ${streamed.counter.pulls} chunks)`);
  assert.equal(streamed.counter.cancelled, true, "the rest of an oversized body is cancelled");
});

test("a failed listing leaves the other provider's matches with a trusted origin number", async () => {
  const sources = ["missing", "available"].map(id => ({ transportUrl: "https://" + id + ".test/manifest.json",
    manifest: { id, name: "Do not display", version: "1", resources: ["subtitles"], types: ["movie"] } }));
  const start = fetched.length;
  routes.set("https://missing.test/subtitles/movie/tt2.json", () => new Response("", { status: 503 }));
  routes.set("https://available.test/subtitles/movie/tt2.json", () => Response.json({ subtitles: [
    { id: "good", lang: "fr", url: "https://subs.test/good.srt", sourceNumber: 1, label: "spoofed" },
  ] }));
  assert.deepEqual(await addon.fetchSubtitles(sources, "movie", "tt2"), [
    { id: "good", lang: "fr", url: "https://subs.test/good.srt", label: "FR", sourceNumber: 2 },
  ]);
  assert.equal(fetched.length - start, 2, "only the two existing listing requests");
});

test("the add-on listing keeps three files per language and twelve in total, labelled by language and number", async () => {
  const subtitles = [
    ...["1", "2", "3", "4", "5"].map((n) => ({ id: `en${n}`, url: `https://subs.test/en${n}.srt`, lang: "en" })),
    { id: "other-scheme", url: "ftp://subs.test/other.srt", lang: "fr" },
    { id: "fr1", url: "https://subs.test/fr1.srt", lang: "fr", label: "<b>add-on label</b>", extra: "dropped" },
    { id: "fr2", url: "https://subs.test/fr2.srt", lang: "FR" },
    { id: "de1", url: "https://subs.test/de1.srt", lang: "de" },
    ...["es", "it", "pt", "nl", "sv"].flatMap((lang) =>
      ["1", "2"].map((n) => ({ id: `${lang}${n}`, url: `https://subs.test/${lang}${n}.srt`, lang }))),
  ];
  routes.set("https://subs.test/subtitles/movie/tt1.json", () => Response.json({ subtitles }));
  const source = { transportUrl: "https://subs.test/manifest.json", manifest: { id: "subs", name: "Subs", version: "1.0.0", resources: ["subtitles"], types: ["movie"] } };

  const kept = await addon.fetchSubtitles([source], "movie", "tt1");

  assert.deepEqual(kept.map(({ label }) => label), [
    "EN 1", "EN 2", "EN 3", "FR 1", "FR 2", "DE", "ES 1", "ES 2", "IT 1", "IT 2", "PT 1", "PT 2",
  ]);
  assert.deepEqual(kept.map(({ id }) => id), ["en1", "en2", "en3", "fr1", "fr2", "de1", "es1", "es2", "it1", "it2", "pt1", "pt2"]);
  assert.deepEqual(Object.keys(kept[3]).sort(), ["id", "label", "lang", "url"], "only known fields leave the add-on boundary");
  assert.equal(kept.some(({ url }) => !/^https?:\/\//.test(url)), false, "the existing URL admission still applies");
});

test("stream rows keep exact provider identity and ordered manual choices without another read", async () => {
  const { streamSubtitleChoices } = await import("./streamSubtitles.ts");
  const manifest = { id: "example", resources: ["subtitles", "stream"], types: ["movie"], name: "Same" };
  const sources = ["one", "two"].map(key => ({ transportUrl: "https://installed.example.org/" + key + "/manifest.json", manifest }));
  const host = "https://media.example.org/";
  const first = { id: "1", lang: "fr", url: host + "a" };
  const row = { url: host + "feature.mp4", subtitles: [first, null, "bad",
    { id: "2", lang: "fr", url: host + "b.srt" },
    { id: "3", lang: "zh-Hant", url: host + "c.vtt", label: "Signs", forced: true },
    { id: "4", lang: "en", url: "https://other.example.org/c.srt" },
    { id: "5", lang: "en", url: host + "signed.srt?sample=1" },
    { id: "6", lang: "en", url: host + "d.srt", requestHeaders: {} },
    { id: "7", lang: "en", url: host + "e.srt", label: "https://unlisted.example.org/file" },
  ] };
  const groups = sources.map(({ transportUrl }) => ({ transportUrl, streams: [row] }));
  const before = fetched.length;
  for (const [n, key] of ["one", "two"].entries()) {
    routes.set("https://installed.example.org/" + key + "/subtitles/movie/tt123.json", ok(JSON.stringify({
      subtitles: [{ id: String(n + 1), lang: "fr", url: host + key + ".srt" }],
    })));
  }
  const indexed = await addon.fetchSubtitles(sources, "movie", "tt123");
  assert.equal(indexed.length, 2);
  const files = streamSubtitleChoices(row, [groups[0]], sources, []);
  assert.deepEqual(files.map(file => file.label), ["FR", "FR 2", "ZH-HANT · Signs · Forced", "EN"]);
  assert.deepEqual(streamSubtitleChoices(row, [groups[0]], sources, indexed).map(file => file.id), ["2", "3", "7"]);
  assert.deepEqual(streamSubtitleChoices(row, [groups[1]], sources, indexed).map(file => file.id), ["1", "3", "7"]);
  assert.deepEqual(streamSubtitleChoices(row, groups, sources, []), []);
  assert.deepEqual(streamSubtitleChoices(row, [groups[0]], [sources[1]], []), []);
  assert.equal(fetched.length - before, 2, "only the already requested indexes are read");
});

test("rejected duplicate stream rows cannot consume another valid file's identity", async () => {
  const { streamSubtitleChoices } = await import("./streamSubtitles.ts");
  const transportUrl = "https://installed.example.org/manifest.json";
  const host = "https://media.example.org/";
  const rows = [["X", "a"], ["Y", "a"], ["Y", "b"], ["Y", "c"], ["Z", "c"], ["W", "d"]];
  const stream = { url: host + "feature.mp4", subtitles: rows.map(([id, name]) => ({
    id, url: host + name + ".srt", lang: id === "W" ? "fr-CA" : "fr",
  })) };
  const files = streamSubtitleChoices(stream, [{ transportUrl, streams: [stream] }], [{ transportUrl }], []);
  assert.deepEqual(files.map(file => file.id), ["X", "Y", "Z"], "first accepted file wins within the language limit");
});

test("same-source captions expose a trustworthy regional label and SDH without fetching a file", async () => {
  const { streamSubtitleChoices } = await import("./streamSubtitles.ts");
  const transportUrl = "https://installed.example.org/manifest.json";
  const host = "https://media.example.org/";
  const stream = { url: host + "feature.mp4", subtitles: [
    { id: "a", url: host + "a.srt", lang: "por", label: "Portuguese (Brazil)", hearingImpaired: true },
    { id: "b", url: host + "b.srt", lang: "pt-PT", label: "Portuguese (Brazil)" },
    { id: "c", url: host + "c.srt", lang: "zh", label: "Traditional Chinese [SDH]", sdh: true },
  ] };
  const before = fetched.length;
  const files = streamSubtitleChoices(stream, [{ transportUrl, streams: [stream] }], [{ transportUrl }], []);
  assert.deepEqual(files.map(row => row.lang.toLowerCase()), ["pt-br", "pt-pt", "zh-hant"]);
  assert.equal(files[0].label, "PT-BR · Portuguese (Brazil) · SDH");
  assert.equal(files[2].label, "ZH-HANT · Traditional Chinese [SDH]");
  assert.equal(fetched.length, before);
});
