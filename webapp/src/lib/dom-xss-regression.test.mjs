import test from "node:test";
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";
import { escapeHtml } from "./dom.ts";
import * as timingContract from "./subtitleTimingContract.ts";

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
  const mount = Function("document", "icon", "escapeHtml", js + ";return mountControls;")(document, () => "", escapeHtml);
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
  assert.ok(markup.includes('class="seg selected"'));
  assert.equal(segmented([{ value: "1080", label: "1080p", on: false }], "set-quality", "quality"),
    '<div class="segmented" role="group"><button class="seg" data-action="set-quality" data-quality="1080">1080p</button></div>');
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
  const source = sourcePart("./addon.ts", "export function keepSubtitleTracks(", "/** Fetch subtitle options");
  const js = stripTypeScriptTypes(source.replace(/^export /gm, ""), { mode: "strip" }) + ";return keepSubtitleTracks;";
  return Function("WEB_MAX_PER_LANGUAGE", "WEB_MAX_TRACKS", js)(timingContract.WEB_MAX_PER_LANGUAGE, timingContract.WEB_MAX_TRACKS);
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
