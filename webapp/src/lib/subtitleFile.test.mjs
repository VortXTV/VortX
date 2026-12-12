// A viewer's own subtitle file on the web player (design S6, task W6): the size bound is checked before the
// file is read, the content decides the format (SRT, WebVTT, ASS or SSA; anything else is refused), bytes
// decode with a fallback, the file becomes plain text cues and a WebVTT built from them, and its key is a hash
// of its bytes, so the same file always has the same key whatever it is called and the name is never in it.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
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

const { readSubtitleFile } = await import("./subtitleFile.ts");
const { VIEWER_FILE_MAX_BYTES, SUBTITLE_KEY_PREFIXES } = await import("./subtitleTimingContract.ts");

/** A picked file: a name, a declared size, and bytes that are counted each time they are read. */
function pickedFile(name, content, { size } = {}) {
  const bytes = typeof content === "string" ? new TextEncoder().encode(content) : content;
  return {
    name,
    size: size ?? bytes.byteLength,
    reads: 0,
    async arrayBuffer() {
      this.reads += 1;
      return bytes.slice().buffer;
    },
  };
}

const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");
const SRT = "1\r\n00:00:01,000 --> 00:00:02,500\r\n<i>Hello</i> there\r\n\r\n2\r\n00:01:02,050 --> 00:01:03,100\r\nSecond line\r\nand more\r\n";
const SRT_CUES = [
  { startMs: 1_000, endMs: 2_500, text: "Hello there" },
  { startMs: 62_050, endMs: 63_100, text: "Second line\nand more" },
];

test("a file over the size bound is refused before it is read; a file at the bound is read", async () => {
  const big = pickedFile("big.srt", SRT, { size: VIEWER_FILE_MAX_BYTES + 1 });
  assert.deepEqual(await readSubtitleFile(big), { ok: false, reason: "tooBig" });
  assert.equal(big.reads, 0, "the bytes of a file over the bound are never read");

  const padding = " ".repeat(VIEWER_FILE_MAX_BYTES - new TextEncoder().encode(SRT).byteLength);
  const atBound = pickedFile("bound.srt", SRT + padding);
  assert.equal(atBound.size, VIEWER_FILE_MAX_BYTES);
  const result = await readSubtitleFile(atBound);
  assert.equal(result.ok, true, "exactly the bound is allowed");
  assert.equal(atBound.reads, 1, "read once");

  const lying = pickedFile("lying.srt", SRT + padding + "  ", { size: 10 });
  assert.deepEqual(await readSubtitleFile(lying), { ok: false, reason: "tooBig" }, "bytes past the bound are refused whatever the size said");

  for (const size of [-1, Number.NaN, Number.POSITIVE_INFINITY]) {
    const odd = pickedFile("odd.srt", SRT, { size });
    assert.equal((await readSubtitleFile(odd)).ok, false, `size ${size}`);
    assert.equal(odd.reads, 0, `size ${size} is never read`);
  }
});

test("SRT, WebVTT, ASS and SSA files become plain text cues, named by the file", async () => {
  const files = {
    "Movie.2019.en.srt": SRT,
    "styled.vtt": "WEBVTT\n\nNOTE made by hand\n\n00:01.000 --> 00:02.500 line:10%\n<v Ann><b>Hello</b> there</v>\n\nid-2\n00:01:02.050 --> 00:01:03.100\nSecond line\nand more\n",
    "no-header.vtt": "00:00:01.000 --> 00:00:02.500\nHello there\n\n00:01:02.050 --> 00:01:03.100\nSecond line\nand more\n",
    "dialogue.ass": [
      "[Script Info]", "ScriptType: v4.00+", "", "[V4+ Styles]", "Format: Name, Fontname", "Style: Default,Arial", "",
      "[Events]", "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
      "Dialogue: 0,0:01:02.05,0:01:03.10,Default,,0,0,0,,Second line\\Nand more",
      "Dialogue: 0,0:00:01.00,0:00:02.50,Default,,0,0,0,,{\\an8\\i1}Hello{\\i0} there",
    ].join("\r\n"),
    "old.ssa": [
      "[Script Info]", "ScriptType: v4.00", "", "[Events]",
      "Format: Marked, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
      "Dialogue: Marked=0,0:00:01.00,0:00:02.50,*Default,NTP,0000,0000,0000,!Effect,Hello there",
      "Dialogue: Marked=0,0:01:02.05,0:01:03.10,*Default,NTP,0000,0000,0000,!Effect,Second line\\Nand more",
    ].join("\n"),
  };
  for (const [name, text] of Object.entries(files)) {
    const result = await readSubtitleFile(pickedFile(name, text));
    assert.equal(result.ok, true, name);
    const { sub } = result;
    assert.deepEqual(sub.cues, SRT_CUES, `${name}: the cues, sorted, as plain text`);
    assert.equal(sub.label, name, `${name}: named by its file name`);
    assert.equal(sub.lang, "", `${name}: the language of a file is not known`);
    assert.equal(Object.isFrozen(sub), true);
    assert.equal(
      sub.vtt,
      "WEBVTT\n\n00:00:01.000 --> 00:00:02.500\nHello there\n\n00:01:02.050 --> 00:01:03.100\nSecond line\nand more\n",
      `${name}: the track's WebVTT is built from the plain cues, with no styling or cue settings`,
    );
  }
});

test("archives, pages, pictures, empty files, plain text and failed reads are refused as unreadable", async () => {
  const zip = new Uint8Array([0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00, 0x08, 0x00, ...new TextEncoder().encode(SRT)]);
  const png = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52]);
  const refused = [
    pickedFile("subs.zip", zip),
    pickedFile("subs.srt", zip),
    pickedFile("poster.png", png),
    pickedFile("page.srt", `<!doctype html><html><body><pre>${SRT}</pre></body></html>`),
    pickedFile("empty.srt", ""),
    pickedFile("notes.srt", "Just some words.\nNo timing here.\n"),
    pickedFile("named.vtt", "Just some words.\n"),
    pickedFile("untimed.ass", "[Script Info]\n\n[Events]\nFormat: Layer, Start, End, Text\n"),
  ];
  for (const file of refused) {
    assert.deepEqual(await readSubtitleFile(file), { ok: false, reason: "unreadable" }, file.name);
  }
  const broken = { name: "gone.srt", size: 100, arrayBuffer: () => Promise.reject(new Error("NotReadableError")) };
  assert.deepEqual(await readSubtitleFile(broken), { ok: false, reason: "unreadable" }, "a read that fails");
});

test("UTF-8 with or without a mark, UTF-16 in both byte orders and Latin-1 bytes decode", async () => {
  const text = "1\n00:00:01,000 --> 00:00:02,000\nCafé déjà vu, naïve\n";
  const utf16 = (value, littleEndian) => {
    const bytes = new Uint8Array(2 + value.length * 2);
    const view = new DataView(bytes.buffer);
    view.setUint16(0, 0xfeff, littleEndian);
    for (let index = 0; index < value.length; index += 1) view.setUint16(2 + index * 2, value.charCodeAt(index), littleEndian);
    return bytes;
  };
  const latin1 = Uint8Array.from(text, (char) => char.charCodeAt(0));
  const encodings = {
    "utf8.srt": new TextEncoder().encode(text),
    "utf8-bom.srt": new Uint8Array([0xef, 0xbb, 0xbf, ...new TextEncoder().encode(text)]),
    "utf16le.srt": utf16(text, true),
    "utf16be.srt": utf16(text, false),
    "latin1.srt": latin1,
  };
  for (const [name, bytes] of Object.entries(encodings)) {
    const result = await readSubtitleFile(pickedFile(name, bytes));
    assert.equal(result.ok, true, name);
    assert.deepEqual(result.sub.cues, [{ startMs: 1_000, endMs: 2_000, text: "Café déjà vu, naïve" }], name);
  }
});

test("the key is the file kind and a hash of the bytes: the same bytes always have the same key, the name never shows", async () => {
  const bytes = new TextEncoder().encode(SRT);
  const first = await readSubtitleFile(pickedFile("Secret Holiday Video.srt", bytes));
  const renamed = await readSubtitleFile(pickedFile("copy (2).srt", bytes));
  const again = await readSubtitleFile(pickedFile("Secret Holiday Video.srt", bytes));
  assert.equal(first.sub.key, `${SUBTITLE_KEY_PREFIXES.file}${sha256(bytes)}`, "file: and the SHA-256 of the bytes");
  assert.equal(renamed.sub.key, first.sub.key, "another name, the same bytes: the same key");
  assert.equal(again.sub.key, first.sub.key, "read again: the same key");
  assert.doesNotMatch(first.sub.key, /Secret|Holiday|srt/i, "the key holds nothing from the name");

  const edited = await readSubtitleFile(pickedFile("Secret Holiday Video.srt", SRT.replace("Hello", "Hullo")));
  assert.notEqual(edited.sub.key, first.sub.key, "other bytes: another key");
  const bom = await readSubtitleFile(pickedFile("bom.srt", new Uint8Array([0xef, 0xbb, 0xbf, ...bytes])));
  assert.deepEqual(bom.sub.cues, first.sub.cues);
  assert.notEqual(bom.sub.key, first.sub.key, "the key follows the bytes, not the decoded text");
});

test("without Web Crypto a file gets a key for this play only, which the timing store does not save", async () => {
  const descriptor = Object.getOwnPropertyDescriptor(globalThis, "crypto");
  Object.defineProperty(globalThis, "crypto", { configurable: true, value: {} });
  try {
    const one = await readSubtitleFile(pickedFile("a.srt", SRT));
    const two = await readSubtitleFile(pickedFile("b.srt", SRT.replace("Hello", "Hullo")));
    assert.equal(one.ok && two.ok, true, "the file still plays");
    for (const { sub } of [one, two]) {
      assert.ok(sub.key.startsWith(SUBTITLE_KEY_PREFIXES.file), sub.key);
      assert.doesNotMatch(sub.key, /^file:[A-Za-z0-9._:~-]{1,200}$/, "outside the saved key alphabet, so it is never saved");
    }
    assert.notEqual(one.sub.key, two.sub.key, "two files are told apart");
  } finally {
    Object.defineProperty(globalThis, "crypto", descriptor);
  }
});

test("a label is the file name without control or direction characters, bounded, or the format when nothing is left", async () => {
  const label = async (name) => (await readSubtitleFile(pickedFile(name, SRT))).sub.label;
  assert.equal(await label("  My\tfile\u0000\u001b[31m.srt \n"), "My file[31m.srt");
  assert.equal(await label("evil\u202etrs.exe"), "eviltrs.exe", "direction overrides are removed");
  assert.equal(await label("\u2066a\u2069\u200f b.srt"), "a b.srt");
  const long = await label(`${"x".repeat(300)}.srt`);
  assert.ok(long.length <= 80 && long.startsWith("xxx"), "a long name is cut");
  assert.equal(await label(""), "SRT", "no name: the format");
  assert.equal(await label("\u0000\u0007"), "SRT");
  const ass = await readSubtitleFile(pickedFile("", "[Script Info]\n\n[Events]\nFormat: Layer, Start, End, Text\nDialogue: 0,0:00:01.00,0:00:02.00,Hi\n"));
  assert.equal(ass.sub.label, "ASS");
});

test("cue text that looks like markup stays text in the cues and is escaped in the WebVTT", async () => {
  const hostile = '1\n00:00:01,000 --> 00:00:02,000\n&lt;b&gt;bold&lt;/b&gt; <img src=x onerror="x()"> --> & more\n';
  const result = await readSubtitleFile(pickedFile("hostile.srt", hostile));
  assert.equal(result.sub.cues[0].text, '<b>bold</b>  --> & more', "tags are removed, entities become literal text");
  assert.match(result.sub.vtt, /\n&lt;b&gt;bold&lt;\/b&gt;  --&gt; &amp; more\n/);
  assert.equal(result.sub.vtt.split("\n").filter((line) => line.includes("-->")).length, 1, "cue text cannot open a second cue");
});
