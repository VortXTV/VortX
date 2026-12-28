import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";

registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL)
    return { url: new URL(specifier + ".ts", context.parentURL).href, shortCircuit: true };
  return next(specifier, context);
} });
globalThis.fetch = () => assert.fail("no translation, file or media requests");
const { translateCaptions } = await import("./captionTranslation.ts");
const { readSubtitleFile } = await import("./subtitleFile.ts");
const own = async (middle = "Two") => (await readSubtitleFile(new File([
  "1\n00:00:01,120 --> 00:00:01,900\nOne\n\n2\n00:00:03,000 --> 00:00:04,000\n" + middle +
  "\n\n3\n00:00:05,120 --> 00:00:05,900\nThree\n"
], "local.srt"))).sub;
const pair = { sourceLanguage: "en", targetLanguage: "es" };
const job = (native, file, life = new AbortController(), current = () => true) =>
  translateCaptions(native, file, pair, life.signal, current, { isActive: false });

test("downloadable, downloading, unsupported and unverified pairs never create a translator", async () => {
  const file = await own();
  for (const state of ["downloadable", "downloading", "unavailable", "unknown", undefined]) {
    let created = false;
    const native = { availability: async () => state, create: () => { created = true; } };
    await assert.rejects(job(native, file));
    assert.equal(created, false);
  }
});

test("only the exact picked, complete, text file can reach local translation", async () => {
  const file = await own();
  let calls = 0;
  const native = { availability: async () => { calls++; return "available"; } };
  for (const invalid of [{ ...file }, await own("bad\ufffd"), await own(""), await own("a".repeat(4097))])
    await assert.rejects(job(native, invalid));
  assert.equal(calls, 0);
});

test("translations keep each original cue time across a blank response and the translator is released", async () => {
  let released = 0;
  const native = { availability: async () => "available", create: async options => {
    assert.equal(options.sourceLanguage, "en");
    assert.equal(options.targetLanguage, "es");
    return { translate: async text => ({ One: "Uno", Two: "", Three: "Tres" }[text]),
      destroy: () => { released++; } };
  } };
  const file = await own();
  const translated = await job(native, file);
  assert.deepEqual(translated, [
    { startMs: 1120, endMs: 1900, text: "Uno" },
    { startMs: 5120, endMs: 5900, text: "Tres" },
  ]);
  assert.equal(file.cues[2].text, "Three");
  assert.equal(released, 1);
});

test("cancel, revoked viewer and invalid output reject every unfinished result", async () => {
  const file = await own();
  for (const end of ["abort", "changed", "invalid"]) {
    let released = false, live = true;
    const life = new AbortController();
    const native = { availability: async () => "available", create: async () => ({
      async translate(text) {
        if (text === "Two") {
          if (end === "abort") life.abort();
          if (end === "changed") live = false;
          if (end === "invalid") return "bad\u0000";
        }
        return "translated";
      }, destroy() { released = true; },
    }) };
    await assert.rejects(job(native, file, life, () => live));
    assert.equal(released, true);
  }
});

test("a model removed while waiting or a fresh transient gesture cannot authorize a pack download", async () => {
  const file = await own();
  let created = 0;
  const activation = { isActive: false };
  const native = { availability: async () => { activation.isActive = true; return "available"; },
    create: () => { created++; throw Error("unexpected creation"); } };
  const life = new AbortController();
  await assert.rejects(translateCaptions(native, file, pair, life.signal, () => true, activation));
  assert.equal(created, 0);
  let checks = 0;
  activation.isActive = true;
  native.availability = async () => { checks++; return "downloadable"; };
  setTimeout(() => { activation.isActive = false; }, 5);
  await assert.rejects(translateCaptions(native, file, pair, life.signal, () => true, activation));
  assert.equal(checks, 1);
  assert.equal(created, 0);
});

test("the alternate-file worker returns only validated timed lines and rejects a malformed document", async t => {
  const results = [];
  globalThis.self = { postMessage: result => results.push(result) };
  t.after(() => { delete globalThis.self; });
  await import("./captionTranslationFile.ts");
  const send = content => self.onmessage({ data: new File([content], "synthetic.srt") });
  await send("1\n00:00:02,600 --> 00:00:03,700\nFirst line\n\n3\n00:00:06,000 --> 00:00:07,000\nThird line\n");
  await send("1\n00:00:07,000 --> 00:00:06,000\nBad clock\n");
  assert.deepEqual(results, [[
    { startMs: 2600, endMs: 3700, text: "First line" },
    { startMs: 6000, endMs: 7000, text: "Third line" },
  ], null]);
});
