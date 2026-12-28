import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";
import { displayText } from "./displayText.ts";
import { escapeHtml } from "./dom.ts";
import * as timingContract from "./subtitleTimingContract.ts";
import { captionLanguage, sdhCaption } from "./subtitleLanguageFilter.ts";

// Pure modules imported below (subtitleCues and the timing contract it imports) use extension-less imports.
registerHooks({
  resolve(specifier, context, next) {
    if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
      const candidate = new URL(specifier + ".ts", context.parentURL);
      if (existsSync(fileURLToPath(candidate))) return { url: candidate.href, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

// Follow dom.css-image.test.mjs: execute the production markup, avoiding player/transport side effects.
function sourcePart(path, start, end) {
  const source = readFileSync(new URL(path, import.meta.url), "utf8");
  const offset = source.indexOf(start), limit = source.indexOf(end, offset);
  assert.ok(offset >= 0 && limit > offset, "production extraction markers remain exact");
  return source.slice(offset, limit);
}

const controlsSource = sourcePart("./playerControls.ts", "export function mountControls(", "  const $ =");
function controlsShell(ctx) {
  const title = { textContent: "" };
  const stage = { innerHTML: "", querySelector: (selector) => selector === "#pl-title" ? title : null };
  const document = { createElement: () => stage };
  const js = stripTypeScriptTypes(controlsSource.replace(/^export /, "") + "\nreturn stageRoot;\n}", { mode: "strip" });
  const mount = Function("document", "icon", "escapeHtml", "displayText", js + ";return mountControls;")(document, () => "", escapeHtml, displayText);
  mount({ appendChild() {} }, {}, ctx);
  return { stage, title };
}

const toggleSource = sourcePart("../views/settings.ts", "function toggle(", "/** A -/+ stepper");
const toggle = Function(stripTypeScriptTypes(toggleSource, { mode: "strip" }) + ";return toggle;")();
const segmentedSource = sourcePart("../views/settings.ts", "function segmented(", "function toggle(");
const segmented = Function("escapeHtml", stripTypeScriptTypes(segmentedSource, { mode: "strip" }) + ";return segmented;")(escapeHtml);
const labelsSource = sourcePart("../views/settings.ts", "const SOURCE_LABELS:", "let host:");
const rowSource = sourcePart("../views/settings.ts", "function row(", "function profilesSection(");
const reorderSource = sourcePart("../views/settings.ts", "function reorderList(", "// ---- Interaction");
const reorderList = Function("escapeHtml", stripTypeScriptTypes(labelsSource + rowSource + reorderSource, { mode: "strip" }) + ";return reorderList;")(escapeHtml);
const moveSourceText = sourcePart("../views/settings.ts", "function moveSource(", "/** Download the local data");
function sourceMover(saved) {
  const writes = [];
  let renders = 0;
  const move = Function("getSettings", "updateSettings", "rerender",
    stripTypeScriptTypes(labelsSource + moveSourceText, { mode: "strip" }) + ";return moveSource;")(
    () => ({ sourceOrder: saved }), (patch) => writes.push(patch), () => { renders += 1; });
  return { move, writes, renders: () => renders };
}
const attack = '\"><img data-dom-xss-probe src=x onerror="globalThis.__domXss = true"><span data-x="';

test("player skip labels encode runtime persisted values in both text and quoted attributes", () => {
  const { stage } = controlsShell({ title: "Fixture", skipStep: attack });
  assert.equal(stage.innerHTML.includes("<img data-dom-xss-probe"), false);
  assert.equal(stage.innerHTML.includes("&lt;img data-dom-xss-probe"), true);
  assert.equal((stage.innerHTML.match(/<small>[^<]*<\/small>/g) ?? []).length, 2);
  assert.equal((stage.innerHTML.match(/aria-label="Skip (?:back|forward) [^"]* seconds"/g) ?? []).length, 2);
});

test("player retains ordinary numeric skip labels and plain-text add-on titles", () => {
  for (const skipStep of [10, 15, 30]) {
    const { stage, title } = controlsShell({ title: attack, skipStep });
    assert.ok(stage.innerHTML.includes(`aria-label="Skip back ${skipStep} seconds"`));
    assert.ok(stage.innerHTML.includes(`aria-label="Skip forward ${skipStep} seconds"`));
    assert.equal((stage.innerHTML.match(new RegExp(`<small>${skipStep}</small>`, "g")) ?? []).length, 2);
    assert.equal(stage.innerHTML.includes(attack), false);
    assert.equal(title.textContent, attack);
  }
});

test("settings switch attributes use boolean literals for hostile runtime persisted values", () => {
  const markup = toggle("toggle-alerts", attack);
  assert.equal(markup.includes("data-dom-xss-probe"), false);
  assert.ok(markup.includes('class="switch on"'));
  assert.ok(markup.includes('aria-checked="true"'));
});

test("settings switches retain ordinary true and false states", () => {
  assert.ok(toggle("toggle-alerts", true).includes('class="switch on"'));
  assert.ok(toggle("toggle-alerts", true).includes('aria-checked="true"'));
  assert.ok(toggle("toggle-alerts", false).includes('class="switch"'));
  assert.ok(toggle("toggle-alerts", false).includes('aria-checked="false"'));
});

test("segmented controls encode labels and quoted values without changing known control semantics", () => {
  const markup = segmented([{ value: attack, label: attack, on: true }], attack, "quality");
  assert.equal(markup.includes("<img data-dom-xss-probe"), false);
  assert.equal((markup.match(/&lt;img data-dom-xss-probe/g) ?? []).length, 3);
  assert.ok(markup.includes('class="seg selected" aria-pressed="true"'));
  assert.equal(segmented([{ value: "1080", label: "1080p", on: false }], "set-quality", "quality"),
    '<div class="segmented" role="group"><button class="seg" aria-pressed="false" data-action="set-quality" data-quality="1080">1080p</button></div>');
  const named = segmented([{ value: "5", label: "5s", on: true }], "set-auto-skip", "delay", attack);
  assert.equal(named.includes("<img data-dom-xss-probe"), false, "a group name is encoded too");
  assert.ok(named.startsWith('<div class="segmented" role="group" aria-label="&quot;&gt;&lt;img data-dom-xss-probe'), named);
});

test("priority rows tolerate malformed or future saved values without changing the saved input", () => {
  for (const value of [null, false, 42, {}, "torrent"]) assert.equal(reorderList(value), "");
  const saved = ["future-source", "direct", "__proto__", attack, null, { toString: 1 }, "debrid"];
  const before = [...saved];
  const markup = reorderList(saved);
  assert.deepEqual(saved, before);
  assert.equal(markup.includes("data-dom-xss-probe"), false);
  assert.equal(markup.includes("future-source"), false);
  assert.equal((markup.match(/data-action="source-move"/g) ?? []).length, 4);
  assert.ok(markup.includes('data-type="direct" data-dir="-1" disabled'));
  assert.ok(markup.includes('data-type="debrid" data-dir="1" disabled'));
  assert.ok(markup.indexOf("Plain HTTP/HTTPS") < markup.indexOf("Real-Debrid"));
});

test("priority movement swaps adjacent visible types while preserving unsupported entries in place", () => {
  const future = { kind: "future-source" };
  const saved = ["direct", "future-source", "__proto__", null, future, "debrid", "torrent"];
  const { move, writes, renders } = sourceMover(saved);
  assert.equal(move("direct", 1), true);
  assert.deepEqual(writes, [{ sourceOrder: ["debrid", "future-source", "__proto__", null, future, "direct", "torrent"] }]);
  assert.deepEqual(saved, ["direct", "future-source", "__proto__", null, future, "debrid", "torrent"]);
  assert.equal(renders(), 1);
  const up = sourceMover(saved);
  up.move("debrid", -1);
  assert.deepEqual(up.writes, writes);
});

test("invalid priority movements cannot write settings or rerender", () => {
  for (const saved of [null, {}, "direct", ["direct", "future-source", "debrid"]]) {
    const mover = sourceMover(saved);
    mover.move("__proto__", 1);
    mover.move("future-source", -1);
    mover.move("direct", 0);
    mover.move("direct", 0.5);
    mover.move("direct", -1);
    mover.move("debrid", 1);
    assert.deepEqual(mover.writes, []);
    assert.equal(mover.renders(), 0);
  }
});

// Subtitle files (design S5, task W0): add-on languages become menu labels and file text becomes cues.
function subtitleListing() {
  const source = sourcePart("./addon.ts", "const subtitleOrigins =", "/** Fetch subtitle options");
  const js = stripTypeScriptTypes(source.replace(/^export /gm, ""), { mode: "strip" }) + ";return keepSubtitleTracks;";
  return Function("WEB_MAX_PER_LANGUAGE", "WEB_MAX_TRACKS", "captionLanguage", "sdhCaption", js)(
    timingContract.WEB_MAX_PER_LANGUAGE, timingContract.WEB_MAX_TRACKS, captionLanguage, sdhCaption);
}
function subtitleMenuItems() {
  const source = sourcePart("./playerControls.ts", "function menuItems(", "export function mountControls(");
  return Function("escapeHtml", stripTypeScriptTypes(source, { mode: "strip" }) + ";return menuItems;")(escapeHtml);
}

test("subtitle labels built from hostile add-on languages stay text in the subtitle menu", () => {
  const tracks = subtitleListing()([
    { id: "1", url: "https://subs.test/1.srt", lang: attack },
    { id: "2", url: "https://subs.test/2.srt", lang: attack },
  ]);
  const rows = tracks.map((track, index) => ({ label: track.label, value: String(index), active: index === 0 }));
  const markup = subtitleMenuItems()(rows, "player-subtitle");
  assert.equal(/<img/i.test(markup), false);
  assert.equal((markup.match(/&lt;IMG DATA-DOM-XSS-PROBE/g) ?? []).length, 2);
  assert.equal((markup.match(/<button /g) ?? []).length, 2);
  assert.ok(markup.includes(" 1</button>") && markup.includes(" 2</button>"));
});

test("subtitle file text becomes escaped cue text and the player pipeline never parses it as HTML", async () => {
  const { subtitleTextToVtt } = await import("./subtitleCues.ts");
  const hostile = '<img data-dom-xss-probe src=x onerror="globalThis.__domXss = true"> --> <script>x()</script>';
  const vtt = subtitleTextToVtt([
    "[Script Info]", "", "[Events]",
    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    `Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,${hostile}\\N\\N\\Nlast`,
  ].join("\n"));
  assert.equal(/<img|<script/i.test(vtt), false);
  assert.ok(vtt.includes("&lt;img data-dom-xss-probe"));
  assert.equal(vtt.split("\n").filter((line) => line.includes("-->")).length, 1, "cue text cannot open a second cue");
  assert.equal(/\n\n[^\n]*last/.test(vtt), false, "blank lines inside cue text cannot end the cue early");
  const pipeline = sourcePart("./player.ts", "async function addSubtitleTracks(", "/** Render an inline error");
  assert.doesNotMatch(pipeline, /innerHTML|outerHTML|insertAdjacentHTML|DOMParser|createContextualFragment|document\.write/);
});

// Subtitle timing (design S5, task W4): retiming an add-on file moves its cue times in place. Cue text stays
// what the browser parsed from the escaped WebVTT, and nothing in the timing layer makes markup or sends data.
test("timing a subtitle track only moves cue times: no cue text, markup, track source or network write", () => {
  const timing = sourcePart("./player.ts", "// ---- Subtitle timing", "export const __playerTestHooks");
  assert.match(timing, /cue\.startTime = startTime/, "the extraction covers the cue rewrite");
  assert.doesNotMatch(timing, /innerHTML|outerHTML|insertAdjacentHTML|DOMParser|createContextualFragment|document\.|getCueAsHTML/);
  assert.doesNotMatch(timing, /\.text\s*=[^=]|\.src\s*=[^=]|\bfetch\(|sendBeacon|XMLHttpRequest|WebSocket/);
});

// Subtitle cues (design S3 and S5, task W1): the timing tools list cue text, so a parsed cue must be plain
// text that only ever reaches markup through escapeHtml, and the cue module itself has no DOM sink.
test("parsed subtitle cues are plain text whatever markup the file carries", async () => {
  const { parseSubtitle } = await import("./subtitleCues.ts");
  const hostile = '<img data-dom-xss-probe src=x onerror="globalThis.__domXss = true">';
  const entity = "&lt;img data-dom-xss-probe src=x onerror=x&gt;";
  const files = {
    srt: `1\n00:00:01,000 --> 00:00:02,000\n<i>${hostile}</i>${attack}\n${entity}\n`,
    vtt: `WEBVTT\n\n00:00:01.000 --> 00:00:02.000\n<v ${attack}>${hostile}</v>\n${entity}\n`,
    ass: `[Script Info]\n\n[Events]\nFormat: Layer, Start, End, Text\nDialogue: 0,0:00:01.00,0:00:02.00,${hostile}\\N${entity}\n`,
  };
  for (const [format, text] of Object.entries(files)) {
    const parsed = parseSubtitle(text);
    assert.equal(parsed?.format, format);
    assert.equal(parsed.cues.length, 1, `${format}: one cue`);
    const markup = parsed.cues.map((cue) => `<li>${escapeHtml(cue.text)}</li>`).join("");
    assert.equal(/<(?!\/?li>)/i.test(markup), false, `${format}: escaped cue text opens no element`);
  }
  assert.equal(parseSubtitle(files.srt).cues[0].text.includes("<img"), true, "an entity decodes to literal text, kept as text");
  const module = readFileSync(new URL("./subtitleCues.ts", import.meta.url), "utf8");
  assert.doesNotMatch(module, /innerHTML|outerHTML|insertAdjacentHTML|DOMParser|createContextualFragment|document\.|\beval\(|new Function/);
});

test("an HTML page or markup document served as a subtitle file is refused, not parsed for cues", async () => {
  const { parseSubtitle, subtitleTextToVtt } = await import("./subtitleCues.ts");
  for (const page of [
    `<!doctype html><html><body><pre>1\n00:00:01,000 --> 00:00:02,000\n${attack}</pre></body></html>`,
    `\uFEFF  <html>\n1\n00:00:01,000 --> 00:00:02,000\nHi\n</html>`,
    `<?xml version="1.0"?><tt><p begin="00:00:01.000" end="00:00:02.000">${attack}</p></tt>`,
  ]) {
    assert.equal(parseSubtitle(page), null);
    assert.equal(parseSubtitle(page, "named.vtt"), null);
    assert.equal(subtitleTextToVtt(page), null, "no track is made from it either");
  }
});

// Subtitle timing menu (design S2, S3 and S5, task W5): the Timing group, the frame rate list, the line
// picker and the ear bar are built as markup from copy, frame ratio labels, cue text and file names. Every
// one of them must stay text, in element content and in quoted attributes alike.
test("the Timing group, frame rate list, line picker and ear bar keep labels, file names and cue text as text", async () => {
  const { createFakeDom } = await import("./fixtures/fakeDom.mjs");
  const { timingGroupMarkup, ratioListMarkup, linePickerMarkup, lineRowsMarkup, earBarMarkup } = await import("./playerTiming.ts");
  const fileName = `${attack}.srt`;
  const cueText = `${attack}\n<b data-x="cue">second</b> line &amp; more`;
  const views = {
    group: timingGroupMarkup({
      title: attack,
      status: [attack, fileName],
      live: true,
      rows: [{ value: attack, label: fileName, detail: attack }, { value: "R_LINE", label: attack }],
    }),
    ratios: ratioListMarkup(attack, [{ value: attack, label: fileName, checked: true }, { value: "off", label: attack, checked: false }]),
    lines: linePickerMarkup({
      title: fileName,
      waiting: null,
      search: { label: attack, clear: attack, query: attack, noMatch: fileName },
      lines: [{ index: 0, time: attack, text: cueText, best: true }, { index: 1, time: "1:09", text: fileName, best: false }],
    }),
    rows: lineRowsMarkup([{ index: 0, time: attack, text: cueText, best: false }, { index: 1, time: "1:09", text: fileName, best: true }]),
    waiting: linePickerMarkup({ title: attack, waiting: { prompt: fileName, pause: attack }, search: null, lines: [] }),
    ear: earBarMarkup({ prompt: fileName, buttons: [{ value: attack, label: attack, pressed: true }, { value: "see", label: cueText, pressed: null }] }),
  };
  const { document } = createFakeDom();
  for (const [name, markup] of Object.entries(views)) {
    const box = document.createElement("div");
    box.innerHTML = markup;
    assert.equal(box.querySelectorAll("img, b, script, span[data-x]").length, 0, `${name}: no element comes from the text`);
    assert.equal(box.querySelectorAll("[data-dom-xss-probe], [onerror], [data-x]").length, 0, `${name}: no attribute comes from the text`);
    assert.ok(box.textContent.includes(attack) || box.textContent.includes(fileName), `${name}: the text is shown as written`);
  }
  const group = document.createElement("div");
  group.innerHTML = views.group;
  assert.equal(group.querySelector("[data-action]").getAttribute("data-value"), attack, "a quoted value round-trips as text");
  assert.equal(group.querySelector("#pl-timing-status").textContent, attack, "the live status line is text");
  const lines = document.createElement("div");
  lines.innerHTML = views.lines;
  assert.equal(lines.querySelectorAll('[data-action="player-timing-line"]').length, 2, "one control per line");
  assert.equal(lines.querySelectorAll("[data-action]").length, 4, "the lines, the search box and its clear control");
  assert.equal(lines.querySelector("input").getAttribute("value"), attack, "a typed search round-trips as text");
  assert.equal(lines.querySelector("#pl-line-search-status").textContent, fileName, "the search status is text");
  assert.ok(lines.textContent.includes(cueText), "cue text, line breaks and entities included, is kept as written");
  const ear = document.createElement("div");
  ear.innerHTML = views.ear;
  assert.equal(ear.querySelector('[aria-pressed="true"]').getAttribute("data-value"), attack);
});

test("the ear bar is a fixed element of the player template and the markup extraction markers stay where they were", () => {
  const { stage } = controlsShell({ title: attack, skipStep: 10, timing: () => null, onTimingAction: () => false });
  assert.match(stage.innerHTML, /<div class="pl-earbar" id="pl-earbar" role="group" aria-labelledby="pl-earbar-prompt" hidden><\/div>/);
  assert.equal(stage.innerHTML.includes("data-dom-xss-probe"), false);
  const markup = subtitleMenuItems()([{ label: attack, value: attack, active: true }], "player-subtitle");
  assert.equal(/<img/i.test(markup), false, "the shared menu row helper still escapes");
  const module = readFileSync(new URL("./playerTiming.ts", import.meta.url), "utf8");
  const writes = module.match(/\.innerHTML\s*=[^;]*/g) ?? [];
  assert.ok(writes.length > 0, "the extraction covers the ear bar writes");
  for (const write of writes) {
    assert.match(write, /\.innerHTML\s*=\s*(?:""|(?:earBarMarkup|linePickerMarkup|lineRowsMarkup|ratioListMarkup|timingGroupMarkup)\()/, write);
  }
  assert.doesNotMatch(module, /outerHTML|insertAdjacentHTML|DOMParser|createContextualFragment|document\.write|getCueAsHTML/);
  assert.doesNotMatch(module, /\bfetch\(|sendBeacon|XMLHttpRequest|WebSocket|localStorage/, "the timing surfaces send and store nothing");
});

// Own subtitle files (design S6, task W6): a file's name becomes a track label and a subtitle menu row, and its
// text becomes cues in a WebVTT the player attaches. Both stay text, and reading a file sends and stores nothing.
test("an own subtitle file's name and text stay text, and reading it sends and stores nothing", async () => {
  const { readSubtitleFile } = await import("./subtitleFile.ts");
  const hostile = '<img data-dom-xss-probe src=x onerror="globalThis.__domXss = true">';
  const text = `1\n00:00:01,000 --> 00:00:02,000\n<i>${hostile}</i> &lt;script&gt;x()&lt;/script&gt; --> ${attack}\n`;
  const bytes = new TextEncoder().encode(text);
  const result = await readSubtitleFile({ name: `${attack}.srt`, size: bytes.byteLength, arrayBuffer: async () => bytes.slice().buffer });
  assert.equal(result.ok, true);
  assert.equal(/<img|<script|<i>|<span/i.test(result.sub.vtt), false, "the track's WebVTT holds no markup");
  assert.ok(result.sub.vtt.includes("&lt;script&gt;"), "markup written as text in the file stays text");
  assert.equal(result.sub.vtt.split("\n").filter((line) => line.includes("-->")).length, 1, "cue text cannot open a second cue");

  const markup = subtitleMenuItems()([{ label: result.sub.label, value: "0", active: true }], "player-subtitle");
  assert.equal(/<img|<span/i.test(markup), false, "the file name in the subtitle menu is text");
  assert.ok(markup.includes("&lt;img data-dom-xss-probe"));
  const { createFakeDom } = await import("./fixtures/fakeDom.mjs");
  const { document } = createFakeDom();
  const box = document.createElement("div");
  box.innerHTML = markup;
  assert.equal(box.querySelectorAll("img, span, [data-dom-xss-probe], [onerror], [data-x]").length, 0);
  assert.equal(box.textContent, result.sub.label, "shown exactly as named");

  const module = readFileSync(new URL("./subtitleFile.ts", import.meta.url), "utf8");
  assert.doesNotMatch(module, /innerHTML|outerHTML|insertAdjacentHTML|DOMParser|createContextualFragment|document\.|\beval\(|new Function/);
  assert.doesNotMatch(module, /\bfetch\(|sendBeacon|XMLHttpRequest|WebSocket|localStorage|sessionStorage|indexedDB/, "a file is read in memory only");
  const own = sourcePart("./player.ts", "// ---- Own subtitle files", "// ---- Subtitle timing");
  assert.match(own, /element\.label = /, "the extraction covers the own file's track");
  assert.doesNotMatch(own, /innerHTML|outerHTML|insertAdjacentHTML|DOMParser|createContextualFragment|document\.write|\bfetch\(|sendBeacon|XMLHttpRequest|WebSocket/);
});

test("the subtitle file picker is a fixed hidden input of the player template, and the picker and drop code write no markup", () => {
  const { stage } = controlsShell({ title: attack, skipStep: 10, onSubtitleFile: () => undefined });
  assert.match(stage.innerHTML, /<input class="pl-subfile" id="pl-subfile" type="file" hidden tabindex="-1" aria-hidden="true">/);
  const picker = sourcePart("./playerControls.ts", "// ---- own subtitle file", "// ---- snapshot / frame grab");
  assert.match(picker, /onSubtitleFile/, "the extraction covers the picker and drop code");
  assert.doesNotMatch(picker, /innerHTML|outerHTML|insertAdjacentHTML|DOMParser|textContent\s*=|\.label\s*=/);
});
