import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import vm from "node:vm";
import test from "node:test";

const page = readFileSync(new URL("../../app/SourcesShared/ProfilePickerToolsTransferPhonePage.swift", import.meta.url), "utf8");
const script = /static let subtitleScript = #"""\n([\s\S]*?)\n"""#/.exec(page)?.[1];
function browser() {
  const fields = {}, requests = [], events = {};
  let replaced = false;
  function getElementById(id) {
    return fields[id] ??= { disabled: true, files: [], addEventListener(name, fn) { this[name] = fn; } };
  }
  vm.runInNewContext(script, {
    document: { getElementById }, location: { hash: "#" + "01".repeat(32) },
    history: { replaceState(_data, _title, path) { replaced = path === "/"; } },
    window: { addEventListener(name, fn) { events[name] = fn; } },
    fetch: async (path, options) => {
      assert.ok(replaced);
      requests.push({ path, options });
      return { ok: true, json: async () => ({ mode: "subtitle", stage: "waiting-for-file" }) };
    },
    setTimeout() {}, TextDecoder, TextEncoder, Uint8Array, AbortController
  });
  async function send(name, data, size = data.length) {
    const bytes = Uint8Array.from(data);
    fields.file.files = [{ name, size, arrayBuffer: async () => bytes.buffer }];
    fields.file.change();
    await fields.upload.click();
  }
  return { fields, requests, events, send };
}
const ready = () => new Promise(resolve => setImmediate(resolve));

test("the browser script is pinned in CSP and has no external destination", () => {
  assert.ok(script, "missing subtitle-only phone page");
  const digest = createHash("sha256").update(script).digest("base64");
  assert.ok(page.includes("script-src 'sha256-" + digest + "'"));
  assert.doesNotMatch(script, /localStorage|sessionStorage|\.cookie|innerHTML|\/file|https?:|\.sendBeacon|console\./);
});
test("only a deliberate post delivers the displayed subtitle text, never a filename, private metadata or a URL", async () => {
  const samples = [
    ["srt", "1\n00:00:01,000 --> 00:00:02,000\n<i>Hello</i>"],
    ["vtt", "WEBVTT\n\nNOTE private\n\n00:01.000 --> 00:02.000\nHello"],
    ["ass", "[Script Info]\nTitle: private\n[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Default,private,0,0,0,,{\\b1}Hello\n[Fonts]\nfontname: private"],
    ["ssa", "[Script Info]\n[Events]\nFormat: Start,End,Text\nDialogue: 0:00:01.00,0:00:02.00,Hello"]
  ];
  for (const [ext, contents] of samples) {
    const b = browser();
    await ready();
    assert.deepEqual(b.requests.map(r => r.path), ["/state"]);
    assert.equal(b.fields.file.disabled, false);
    await b.send("private." + ext, Buffer.from(contents, ext === "vtt" ? "utf16le" : "utf8"));
    const post = b.requests[1];
    assert.equal(post.path, "/input");
    assert.equal(post.options.headers.Authorization, "Bearer " + "01".repeat(32));
    assert.equal(post.options.headers["Content-Type"], "application/octet-stream");
    assert.equal(post.options.credentials, "omit");
    assert.equal(post.options.mode, "same-origin");
    assert.equal(post.options.redirect, "error");
    // A no-referrer policy can reduce the POST Origin to null. The receiver requires
    // the numeric origin. The QR fragment is already gone before either request.
    assert.equal(post.options.referrerPolicy, "same-origin");
    assert.equal(new TextDecoder().decode(post.options.body).trim(), "1\n00:00:01,000 --> 00:00:02,000\nHello");
    await b.fields.upload.click();
    assert.equal(b.requests.length, 2);
    assert.equal(b.fields.upload.disabled, true);
  }
});
test("invalid subtitles, excessive lengths and navigation never send a file", async () => {
  const b = browser();
  await ready();
  for (const [name, bytes, size] of [
    ["captions.txt", Buffer.from("1\n00:00:01,000 --> 00:00:02,000\nHi")],
    ["movie.ass", Buffer.from("[Script Info]\n[Fonts]\nprivate")],
    ["movie.srt", Buffer.from("https://example.invalid/private.srt")],
    ["movie.srt", Buffer.from([0x50, 0x4b, 0, 0])],
    ["movie.srt", Buffer.from("1\n00:00:01,000 --> 00:00:02,000\nHi"), 8388609]
  ]) await b.send(name, bytes, size);
  b.events.pagehide();
  await b.send("captions.srt", Buffer.from("1\n00:00:01,000 --> 00:00:02,000\nHi"));
  assert.equal(b.requests.length, 1);
});

test("Tools keeps GET private and sends the original backup only to the strict same-origin input", async () => {
  const account = /static let script = #"""\n([\s\S]*?)\n"""#/.exec(page)?.[1];
  for (const mode of ["restore", "repair"]) {
    const fields = {}, requests = [], timers = [];
    let fragmentRemoved = false;
    const document = {
      hidden: false, addEventListener() {},
      getElementById(id) {
        return fields[id] ??= { files: [], addEventListener(name, fn) { this[name] = fn; } };
      }
    };
    vm.runInNewContext(account, {
      document, window: { addEventListener() {} }, location: { hash: "#" + "02".repeat(32) },
      history: { replaceState(_state, _title, path) { fragmentRemoved = path === "/"; } },
      setTimeout(fn) { timers.push(fn); }, clearTimeout() {}, performance: { now: () => 0 },
      fetch: async (path, options) => {
        assert.ok(fragmentRemoved);
        requests.push({ path, options });
        return { ok: true, text: async () => JSON.stringify({ mode, stage: "waiting-for-file" }) };
      }
    });
    await timers.shift()();
    const file = { size: 2 };
    fields.file.files = [file];
    fields.file.change();
    await fields.upload.click();
    assert.deepEqual(requests.map(item => item.path), ["/state", "/input"]);
    const [get, post] = requests.map(item => item.options);
    assert.equal(get.referrerPolicy, "no-referrer");
    assert.equal(post.referrerPolicy, "same-origin");
    assert.equal(post.mode, "same-origin");
    assert.equal(post.redirect, "error");
    assert.equal(post.credentials, "omit");
    assert.equal(post.headers.Authorization, "Bearer " + "02".repeat(32));
    assert.equal(post.body, file);
  }
});
