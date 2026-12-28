import { test } from "node:test";
import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { fileURLToPath } from "node:url";

// Subtitle timing wave, task W1 (design sections 5.6, 5.10 and S5): the web copy of the shared timing
// contract, and the pure cue module the timing tools build on. Subtitle text is untrusted: the parser
// only ever yields plain text cues, and anything that is not SRT, WebVTT or ASS is refused.

registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const sharedFixture = (name) =>
  JSON.parse(readFileSync(new URL(`../../../scripts/tests/fixtures/${name}`, import.meta.url), "utf8"));
const contract = sharedFixture("subtitle-timing-contract.json");
const vectors = sharedFixture("subtitle-timing-vectors.json");
const web = await import("./subtitleTimingContract.ts");
const cues = await import("./subtitleCues.ts");
const contractSource = readFileSync(new URL("./subtitleTimingContract.ts", import.meta.url), "utf8");
const chars = (text) => [...text].length;

// ---- The web contract file against the shared contract -------------------------------------------

test("every named constant has the shared contract value", () => {
  for (const [name, entry] of Object.entries(contract.constants)) {
    assert.equal(web[name], entry.value, name);
  }
});

test("no contract constant is defined anywhere else in the web app", () => {
  const names = Object.keys(contract.constants);
  const definition = new RegExp(`\\b(?:const|let|var)\\s+(${names.join("|")})\\s*[=:]`);
  const offenders = [];
  for (const folder of ["./", "../views/"]) {
    const directory = new URL(folder, import.meta.url);
    for (const file of readdirSync(directory).filter((name) => name.endsWith(".ts"))) {
      if (folder === "./" && file === "subtitleTimingContract.ts") continue;
      const match = definition.exec(readFileSync(new URL(file, directory), "utf8"));
      if (match) offenders.push(`${folder}${file}: ${match[1]}`);
    }
  }
  assert.deepEqual(offenders, [], "each value has one source, imported where it is used");
  for (const name of names) assert.match(contractSource, new RegExp(`export const ${name}\\b`), name);
});

test("frame ratios follow the contract table in order", () => {
  assert.deepEqual(
    web.FRAME_RATIOS.map(({ id, label, numerator, denominator }) => ({ id, label, numerator, denominator })),
    contract.frameRatios,
  );
  for (const ratio of web.FRAME_RATIOS) assert.equal(web.frameRatioById(ratio.id), ratio);
  for (const unknown of ["", "r25_25", "__proto__", "toString"]) assert.equal(web.frameRatioById(unknown), null, unknown);
});

test("every viewer string matches the contract by id, with its detail", () => {
  assert.deepEqual(Object.keys(web.TIMING_COPY).sort(), Object.keys(contract.copy).sort());
  const withDetail = Object.entries(contract.copy).filter(([, entry]) => entry.detail !== undefined);
  assert.deepEqual(Object.keys(web.TIMING_COPY_DETAIL).sort(), withDetail.map(([id]) => id).sort());
  for (const [id, entry] of Object.entries(contract.copy)) {
    assert.equal(web.TIMING_COPY[id], entry.text, id);
    if (entry.detail !== undefined) assert.equal(web.TIMING_COPY_DETAIL[id], entry.detail, `${id} detail`);
  }
});

test("filled copy stays within the length caps", () => {
  const capOf = { notice: "NOTICE_MAX_CHARS", status: "STATUS_MAX_CHARS", info: "STATUS_MAX_CHARS", row: "ROW_LABEL_MAX_CHARS",
    stepLabel: "ROW_LABEL_MAX_CHARS", badge: "ROW_DETAIL_MAX_CHARS" };
  const filled = (text) => text.replaceAll("{d}", contract.fill.d).replaceAll("{label}", contract.fill.label);
  assert.ok(web.FRAME_RATIOS.some((ratio) => ratio.label === contract.fill.label));
  for (const [id, entry] of Object.entries(contract.copy)) {
    const cap = capOf[entry.role];
    if (!cap) continue;
    const text = filled(web.TIMING_COPY[id]);
    assert.ok(chars(text) <= web[cap], `${id} "${text}" is over ${cap}`);
    const detail = web.TIMING_COPY_DETAIL[id];
    if (detail !== undefined) assert.ok(chars(filled(detail)) <= web.ROW_DETAIL_MAX_CHARS, `${id} detail is over ROW_DETAIL_MAX_CHARS`);
  }
});

test("no long dash in the contract file, and the minus sign only in the earlier step labels", () => {
  assert.doesNotMatch(contractSource, /[\u2012-\u2015]/u, "long dash");
  assert.doesNotMatch(contractSource, /\\u201[2-5]/iu, "escaped long dash");
  const minusLines = contractSource.split("\n").filter((line) => line.includes("\u2212")).map((line) => line.trim().split(":")[0]);
  assert.deepEqual(minusLines, ["R_STEP_EARLIER_COARSE", "R_STEP_EARLIER_FINE"]);
  for (const [id, entry] of Object.entries(contract.copy)) {
    if (entry.role === "stepLabel") assert.ok(!web.TIMING_COPY[id].includes("-"), `${id} uses the minus sign, not a hyphen`);
  }
});

test("copy never names a build, flavor, engine or player library", () => {
  const banned = /\b(lib)?mpv\b|media3|exoplayer|avplayer|avkit|aether|ksplayer|ffmpeg|engine|flavou?r|sideload|\blite\b|\bfull\b|store build|play build|hls\.?js/iu;
  for (const text of [...Object.values(web.TIMING_COPY), ...Object.values(web.TIMING_COPY_DETAIL), ...web.FRAME_RATIOS.map((ratio) => ratio.label)]) {
    assert.doesNotMatch(text, banned, text);
  }
});

test("the web setting field, the saved timing key and the subtitle key prefixes match the contract", () => {
  assert.equal(web.AUTO_TIMING_SETTING_FIELD, contract.setting.webField);
  assert.equal(web.AUTO_TIMING_DEFAULT, contract.setting.default);
  assert.equal(web.SUBTITLE_TIMING_STORE_KEY, contract.persistence.webKey);
  assert.deepEqual(web.SUBTITLE_KEY_PREFIXES, contract.persistence.subtitleKeyPrefixes);
});

// ---- Decoding ------------------------------------------------------------------------------------

const bytes = (...parts) => new Uint8Array(Buffer.concat(parts.map((part) => (typeof part === "string" ? Buffer.from(part, "utf8") : Buffer.from(part)))));
const utf16be = (text) => Buffer.from(text, "utf16le").swap16();
const SRT_HEAD = "1\r\n00:00:01,000 --> 00:00:02,500\r\n";

test("byte order marks pick UTF-8, UTF-16LE or UTF-16BE and never leak into the text", () => {
  assert.equal(cues.decodeSubtitleBytes(bytes([0xef, 0xbb, 0xbf], "Ça va")), "Ça va");
  assert.equal(cues.decodeSubtitleBytes(bytes([0xff, 0xfe], Buffer.from("Grüße", "utf16le"))), "Grüße");
  assert.equal(cues.decodeSubtitleBytes(bytes([0xfe, 0xff], utf16be("Grüße"))), "Grüße");
});

test("UTF-16 without a byte order mark is read from its zero bytes", () => {
  assert.equal(cues.decodeSubtitleBytes(bytes(Buffer.from(`${SRT_HEAD}Grüße`, "utf16le"))), `${SRT_HEAD}Grüße`);
  assert.equal(cues.decodeSubtitleBytes(bytes(utf16be(`${SRT_HEAD}Grüße`))), `${SRT_HEAD}Grüße`);
});

test("strict UTF-8 first, then the Latin-1 fallback browsers use (Windows-1252)", () => {
  assert.equal(cues.decodeSubtitleBytes(bytes("déjà vu")), "déjà vu");
  assert.equal(cues.decodeSubtitleBytes(bytes(Buffer.from("Café déjà vu", "latin1"))), "Café déjà vu");
  assert.equal(cues.decodeSubtitleBytes(bytes([0x80, 0x20, 0x93, 0x51, 0x94])), "€ “Q”");
});

test("binary data is refused", () => {
  assert.equal(cues.decodeSubtitleBytes(bytes([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0x0d])), null, "an image");
  assert.equal(cues.decodeSubtitleBytes(bytes([0x50, 0x4b, 0x03, 0x04, 0x14, 0, 0, 0, 0x08, 0])), null, "an archive");
  assert.equal(cues.decodeSubtitleBytes(bytes("abc\u0000def")), null, "text holding NUL");
});

// ---- Parsing -------------------------------------------------------------------------------------

const cue = (startMs, endMs, text) => ({ startMs, endMs, text });

test("dialogue, script headings and arrows inside a timed cue are literal text", () => {
  const body = "Dialogue: left --> right\n[Events]\nDialogue: 0,0:00:10.00,0:00:12.00,Default,,0,0,0,,quoted";
  const text = "1\n00:00:01.000 --> 00:00:02.000\n" + body;
  assert.equal(cues.subtitleFormat(text), "srt");
  for (const [prefix, format] of [["", "srt"], ["WEBVTT\n\n", "vtt"]]) {
    assert.deepEqual(cues.parseSubtitle(prefix + text), { format, cues: [cue(1000, 2000, body)] });
  }
  assert.equal(cues.subtitleFormat("Dialogue: left --> right"), null);
  assert.equal(cues.decodeSubtitleBytes(bytes(Buffer.from("Café", "latin1"))), "Café");
});

test("SRT: indices, CRLF, short fractions, markup removed, entities decoded, broken cues skipped, sorted", () => {
  const srt = [
    "1", "00:00:01,000 --> 00:00:02,500", '<i>Hello</i> <font color="#ff0">there</font>', "",
    "2", "00:00:03,5 --> 00:00:04,25", "{\\an8}Top line", "  second line  ", "",
    "3", "100:00:00,000 --> 100:00:01,000", "Tom &amp; Jerry &lt;3", "",
    "4", "00:00:05,000 --> 00:00:05,000", "zero length", "",
    "5", "00:00:06,000 --> 00:00:07,000", "<b></b>", "",
    "6", "00:00:08,000 --> nonsense", "bad timing", "",
    "7", "00:00:08,000 --> 00:00:09,000", "Fin", "",
  ].join("\r\n");
  assert.deepEqual(cues.parseSubtitle("\uFEFF" + srt), {
    format: "srt",
    cues: [cue(1000, 2500, "Hello there"), cue(3500, 4250, "Top line\nsecond line"), cue(8000, 9000, "Fin"),
      cue(360_000_000, 360_001_000, "Tom & Jerry <3")],
  });
});

test("WebVTT: header, STYLE, REGION and NOTE blocks, cue ids and settings, short times, inline tags", () => {
  const vtt = [
    "WEBVTT - Kind: captions", "Language: en", "",
    "STYLE", "::cue { color: yellow }", "",
    "REGION", "id:fred width:40%", "",
    "NOTE a comment", "over two lines", "",
    "intro", "00:01.000 --> 00:02.000 line:90% align:middle", "<v Bob>Hi</v> &amp; <c.yellow>welcome</c>", "",
    "00:00:03.000 --> 00:00:04.500", "Karaoke <00:00:03.500>word&nbsp;here", "",
    "00:00:10.000 --> 00:00:11.000", "Later", "",
    "00:00:05.000 --> 00:00:06.000", "Out of order", "",
  ].join("\n");
  assert.deepEqual(cues.parseSubtitle(vtt), {
    format: "vtt",
    cues: [cue(1000, 2000, "Hi & welcome"), cue(3000, 4500, "Karaoke word here"), cue(5000, 6000, "Out of order"),
      cue(10_000, 11_000, "Later")],
  });
});

test("ASS: dialogue lines only, the Format line decides the fields, overrides dropped, text kept literal", () => {
  const ass = [
    "[Script Info]", "Title: test", "ScriptType: v4.00+", "",
    "[V4+ Styles]", "Format: Name, Fontname", "Style: Default,Arial", "",
    "[Events]", "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    "Comment: 0,0:00:00.00,0:00:01.00,Default,,0,0,0,,not shown",
    "Dialogue: 0,0:01:02.05,0:01:03.10,Default,,0,0,0,,Fish & chips <3\\hnow",
    "Dialogue: 0,0:00:01.50,0:00:04.00,Default,,0,0,0,,{\\an8}Hello, there\\Nsecond line",
    "Dialogue: 0,0:00:05.00,0:00:05.00,Default,,0,0,0,,zero length",
    "Dialogue: 0,0:00:06.00,0:00:07.00,Default,,0,0,0,,{\\pos(1,2)}",
  ].join("\r\n");
  assert.deepEqual(cues.parseSubtitle(ass), {
    format: "ass",
    cues: [cue(1500, 4000, "Hello, there\nsecond line"), cue(62_050, 63_100, "Fish & chips <3 now")],
  });
  const ssa = [
    "[Script Info]", "ScriptType: v4.00", "", "[Events]",
    "Format: Marked, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    "Dialogue: Marked=0,0:00:02.00,0:00:03.00,Default,NTP,0000,0000,0000,,Old style",
  ].join("\n");
  assert.deepEqual(cues.parseSubtitle(ssa), { format: "ass", cues: [cue(2000, 3000, "Old style")] });
});

test("a line of unclosed tags or override blocks is read in linear time and kept as text", () => {
  // An add-on file is untrusted and parsed on the main thread as soon as a title starts: a markup pattern that
  // scans to the end of the line from every opener would hang the tab for a long line.
  const size = 1 << 20;
  const budgetMs = 1000;
  const timed = (label, text, expected) => {
    const started = performance.now();
    const parsed = cues.parseSubtitle(text);
    const elapsed = performance.now() - started;
    assert.ok(elapsed < budgetMs, `${label} took ${Math.round(elapsed)} ms`);
    assert.equal(parsed?.cues.length, 1, label);
    assert.equal(parsed.cues[0].text, expected, label);
  };
  const srt = (line) => `1\n00:00:01,000 --> 00:00:02,000\n${line}\n`;
  timed("unclosed <", srt("a" + "<".repeat(size)), "a" + "<".repeat(size));
  timed("unclosed {\\", srt("a" + "{\\".repeat(size / 2)), "a" + "{\\".repeat(size / 2));
  const ass = ["[Events]", "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    `Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,a${"{".repeat(size)}`].join("\n");
  timed("unclosed { in ASS", ass, "a" + "{".repeat(size));
  timed("nested <", srt("a" + "<".repeat(size / 2) + ">".repeat(size / 2)), "a");
  // Closed tags and blocks are still removed, and an opener is never matched across another one.
  assert.equal(cues.parseSubtitle(srt("<<i>a</i> < b <b>c</b>"))?.cues[0].text, "<a < b c");
  assert.equal(cues.parseSubtitle(srt("{\\an8}x{\\i1}y{{\\b1}z"))?.cues[0].text, "xy{z");
  // A tag split by another cannot rejoin into one that survives.
  assert.equal(cues.parseSubtitle(srt("<i<b>>x <scr<b>ipt>y</script>"))?.cues[0].text, "x y");
});

test("HTML, XML, JSON, prose, binary and files with no usable cue are refused", () => {
  const refused = {
    "an HTML page around an SRT": "<!doctype html><html><body><pre>1\n00:00:01,000 --> 00:00:02,000\nHi</pre></body></html>",
    "a TTML document": '<?xml version="1.0"?><tt xmlns="http://www.w3.org/ns/ttml"><p begin="00:00:01.000" end="00:00:02.000">Hi</p></tt>',
    "JSON": '{"error":"rate limited","at":"00:00:01,000 --> 00:00:02,000"}',
    "prose": "Just some words without any timing",
    "nothing": "",
    "a header with no cue": "WEBVTT\n\n",
    "an ASS script with no dialogue": "[Script Info]\nTitle: x\n\n[Events]\nFormat: Layer, Start, End, Text\n",
    "text holding NUL": `${SRT_HEAD}Hi\u0000`,
  };
  for (const [what, text] of Object.entries(refused)) assert.equal(cues.parseSubtitle(text), null, what);
  const oversized = `${SRT_HEAD}${"x".repeat(web.VIEWER_FILE_MAX_BYTES)}`;
  assert.equal(cues.parseSubtitle(oversized), null, "text longer than the file bound");
});

test("a name hint only rescues a header-less WebVTT file; the content always decides", () => {
  const headerless = "00:01.000 --> 00:02.000\nShort form\n\n00:03.000 --> 00:04.000\nAgain\n";
  assert.equal(cues.parseSubtitle(headerless), null);
  const expected = { format: "vtt", cues: [cue(1000, 2000, "Short form"), cue(3000, 4000, "Again")] };
  assert.deepEqual(cues.parseSubtitle(headerless, "Movie.EN.vtt"), expected);
  assert.deepEqual(cues.parseSubtitle(headerless, "https://subs.test/file.VTT?token=abc"), expected);
  assert.equal(cues.parseSubtitle(headerless, "Movie.EN.srt"), null);
  assert.equal(cues.parseSubtitle("<html><body>00:01.000 --> 00:02.000</body></html>", "page.vtt"), null);
  assert.equal(cues.parseSubtitle(`${SRT_HEAD}Hi\r\n`, "named.ass")?.format, "srt");
});

test("the cue list is capped at LINE_LIST_MAX_CUES, keeping the first cues of the file", () => {
  const max = web.LINE_LIST_MAX_CUES;
  const time = (ms) => {
    const pad = (value, width) => String(value).padStart(width, "0");
    return `${pad(Math.floor(ms / 3_600_000), 2)}:${pad(Math.floor(ms / 60_000) % 60, 2)}:${pad(Math.floor(ms / 1000) % 60, 2)},${pad(ms % 1000, 3)}`;
  };
  const blocks = Array.from({ length: max + 1 }, (_, index) => `${index + 1}\n${time(index * 1000)} --> ${time(index * 1000 + 500)}\nLine ${index}\n`);
  const parsed = cues.parseSubtitle(blocks.join("\n"));
  assert.equal(parsed.cues.length, max);
  assert.deepEqual(parsed.cues.at(-1), cue((max - 1) * 1000, (max - 1) * 1000 + 500, `Line ${max - 1}`));
});

// ---- Retiming ------------------------------------------------------------------------------------

const frozen = (list) => Object.freeze(list.map((item) => Object.freeze({ ...item })));

test("retime vectors from the shared file", () => {
  assert.ok(vectors.retime.length >= 12);
  for (const vector of vectors.retime) {
    const ratio = web.frameRatioById(vector.ratio);
    assert.ok(ratio, `${vector.id} ratio`);
    assert.deepEqual(cues.retimeCues(frozen(vector.cues), ratio, 0), vector.expected, vector.id);
  }
});

test("the hand value moves both edges by exactly its tenths, after the frame rate ratio", () => {
  const list = frozen([cue(1000, 2000, "One"), cue(60_000, 61_500, "Two")]);
  assert.deepEqual(cues.retimeCues(list, null, 0), list);
  assert.notEqual(cues.retimeCues(list, null, 0)[0], list[0], "a new list of new cues");
  assert.deepEqual(cues.retimeCues(list, null, 1.5), [cue(2500, 3500, "One"), cue(61_500, 63_000, "Two")]);
  assert.deepEqual(cues.retimeCues(list, null, -0.3), [cue(700, 1700, "One"), cue(59_700, 61_200, "Two")]);
  assert.deepEqual(cues.retimeCues(list, null, -2), [cue(-1000, 0, "One"), cue(58_000, 59_500, "Two")],
    "a cue moved before zero keeps its length and simply never shows");
  assert.deepEqual(cues.retimeCues(list, null, 0.1 + 0.2), [cue(1300, 2300, "One"), cue(60_300, 61_800, "Two")], "on the 0.1 s grid");
  assert.deepEqual(cues.retimeCues(list, null, 1.04), [cue(2000, 3000, "One"), cue(61_000, 62_500, "Two")], "an off-grid value is rounded to tenths");
  const ratio = web.frameRatioById("r25_24");
  assert.deepEqual(cues.retimeCues(list, ratio, 2), [cue(1041 + 2000, 2083 + 2000, "One"), cue(62_500 + 2000, 64_062 + 2000, "Two")]);
});

test("a hand value past the bound, or not a number, is refused", () => {
  const list = [cue(1000, 2000, "One")];
  assert.deepEqual(cues.retimeCues(list, null, web.HAND_MAX_ABS_S), [cue(121_000, 122_000, "One")]);
  assert.deepEqual(cues.retimeCues(list, null, -web.HAND_MAX_ABS_S), [cue(-119_000, -118_000, "One")]);
  for (const hand of [web.HAND_MAX_ABS_S + 0.1, -web.HAND_MAX_ABS_S - 0.1, Number.NaN, Number.POSITIVE_INFINITY]) {
    assert.equal(cues.retimeCues(list, null, hand), null, String(hand));
  }
});
