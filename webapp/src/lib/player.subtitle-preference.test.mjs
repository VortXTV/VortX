import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { registerHooks } from "node:module";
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

const values = new Map([
  [
    "vortx.web.settings.v1",
    JSON.stringify({
      subtitleLang: "fr",
      subtitlesMode: "always",
    }),
  ],
]);
globalThis.localStorage = {
  getItem: (key) => (values.has(key) ? values.get(key) : null),
  setItem: (key, value) => values.set(key, String(value)),
  removeItem: (key) => values.delete(key),
  clear: () => values.clear(),
};

const createdTracks = [];
globalThis.document = {
  documentElement: { dataset: {}, style: { setProperty() {}, removeProperty() {} } },
  createElement(tag) {
    assert.equal(tag, "track");
    const element = {
      kind: "",
      srclang: "",
      label: "",
      src: "",
      track: { language: "", mode: "disabled" },
    };
    createdTracks.push(element);
    return element;
  },
};
globalThis.fetch = async () =>
  new Response("WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHello\n", {
    status: 200,
    headers: { "content-type": "text/vtt" },
  });

const player = await import("./player.ts");

function fakeVideo() {
  const children = [];
  const attached = (track) => {
    track.track.language = track.srclang;
    track.track.label = track.label;
    return track;
  };
  return {
    children,
    appendChild(track) {
      children.push(track);
      return attached(track);
    },
    insertBefore(track, reference) {
      children.splice(children.indexOf(reference), 0, track);
      return attached(track);
    },
  };
}

test("real subtitle append path shows the persisted preferred language", async (t) => {
  const video = fakeVideo();
  // Hold the first file until the preferred one has attached, regardless of machine speed.
  const frenchAttached = Promise.withResolvers();
  const respond = globalThis.fetch;
  t.mock.method(globalThis, "fetch", async (url) => {
    if (url.endsWith("/en.vtt")) await frenchAttached.promise;
    return respond();
  });

  assert.equal(typeof player.__playerTestHooks?.addSubtitleTracks, "function");
  await player.__playerTestHooks.addSubtitleTracks(video, [
    { lang: "en", url: "https://example.test/en.vtt" },
    { lang: "fr", url: "https://example.test/fr.vtt" },
  ], undefined, undefined, () => frenchAttached.resolve());

  assert.deepEqual(createdTracks.map((track) => track.srclang), ["fr", "en"]);
  assert.deepEqual(video.children.map((track) => track.srclang), ["en", "fr"]);
  assert.deepEqual(
    video.children.map((track) => track.track.mode),
    ["disabled", "showing"],
  );
});

test("numbered add-on labels reach the tracks and the first file of the preferred language shows", async () => {
  const video = fakeVideo();
  await player.__playerTestHooks.addSubtitleTracks(video, [
    { lang: "en", label: "EN", url: "https://example.test/en.vtt" },
    { lang: "fr", label: "FR 1", url: "https://example.test/fr-1.vtt" },
    { lang: "fr", label: "FR 2", url: "https://example.test/fr-2.vtt" },
    { lang: "de", url: "https://example.test/de.vtt" },
  ]);

  assert.deepEqual(video.children.map((track) => track.label), ["EN", "FR 1", "FR 2", "DE"]);
  assert.deepEqual(video.children.map((track) => track.track.mode), ["disabled", "showing", "disabled", "disabled"]);
});

test("mode policy disables all tracks when off and only always falls back", () => {
  const apply = player.__playerTestHooks?.applySubtitlePreference;
  assert.equal(typeof apply, "function");

  const off = [
    { language: "en", mode: "showing" },
    { language: "fr", mode: "showing" },
  ];
  apply(off, "off", "fr");
  assert.deepEqual(off.map((track) => track.mode), ["disabled", "disabled"]);

  const forced = [
    { language: "en", mode: "disabled" },
    { language: "fr", mode: "disabled" },
  ];
  apply(forced, "forced", "fr");
  assert.deepEqual(forced.map((track) => track.mode), ["disabled", "disabled"]);

  const always = [
    { language: "en", mode: "disabled" },
    { language: "fr", mode: "disabled" },
  ];
  apply(always, "always", "de");
  assert.deepEqual(always.map((track) => track.mode), ["showing", "disabled"]);
});

test("a later exact region gets a place within the three attached file limit", async t => {
  const { updateSettings } = await import("./settings.ts");
  t.after(() => updateSettings({ subtitleLang: "fr" }));
  updateSettings({ subtitleLang: "en-GB", subtitlesMode: "always" });
  const video = fakeVideo();
  await player.__playerTestHooks.addSubtitleTracks(video, ["en-US", "en-US", "en-US", "en-GB"]
    .map((lang, i) => ({ lang, url: "https://example.test/" + i + ".vtt" })));
  assert.deepEqual(video.children.map(row => row.srclang), ["en-US", "en-US", "en-GB"]);
  assert.equal(video.children[2].track.mode, "showing");
});

test("first available cannot silently substitute an incompatible script", () => {
  for (const mode of ["forced", "always"]) {
    const row = { language: "zh-Hans", mode: "disabled", forced: mode === "forced" };
    player.__playerTestHooks.applySubtitlePreference([row], mode, "zh-Hant");
    assert.equal(row.mode, "disabled");
  }
});
