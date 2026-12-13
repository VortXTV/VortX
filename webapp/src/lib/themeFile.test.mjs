import test from "node:test";
import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

// The version 1 theme file on the web: the reader, the colour floors with their fixes and notes, the size caps and
// the custom web styles cleaner, all replayed against the shared fixture that the Apple checks and the Android unit
// tests replay too (scripts/fixtures/theme-file-v1.json). Nothing here applies a theme; these are the rules only.
registerHooks({ resolve(specifier, context, next) {
  if (specifier.startsWith(".") && !/\.[a-z]+$/i.test(specifier) && context.parentURL) {
    const url = new URL(specifier + ".ts", context.parentURL);
    if (existsSync(fileURLToPath(url))) return { url: url.href, shortCircuit: true };
  }
  return next(specifier, context);
} });
const themes = await import("./themeFile.ts");
const css = await import("./themeCss.ts");
const fixture = JSON.parse(readFileSync(new URL("../../../scripts/fixtures/theme-file-v1.json", import.meta.url), "utf8"));

/** The case's file text: objects are written out with this platform's own JSON encoder, text is used as written. */
function caseText(c) {
  if (typeof c.text === "string") return c.text;
  const input = structuredClone(c.input);
  if (c.pad) input[c.pad.key] = (c.pad.before ?? "") + c.pad.char.repeat(c.pad.count) + (c.pad.after ?? "");
  return JSON.stringify(input);
}

function readCase(c) {
  if (typeof c.textBase64 === "string") return themes.validateThemeBytes(Uint8Array.from(Buffer.from(c.textBase64, "base64")));
  return themes.validateTheme(caseText(c));
}

function plainTheme(theme) {
  const out = { name: theme.name };
  if (theme.author !== undefined) out.author = theme.author;
  Object.assign(out, { chrome: theme.chrome, colors: { ...theme.colors }, textScale: theme.textScale,
    cornerScale: theme.cornerScale, depth: theme.depth });
  if (theme.webCss !== undefined) out.webCss = theme.webCss;
  return out;
}

const plainNotes = (notes) => notes.map((n) => ({ code: n.code, field: n.field ?? null }));

test("the fixture is the version this runner reads, and the limits match", () => {
  assert.equal(fixture.schema, "vortx.theme-file.fixture");
  assert.equal(fixture.version, 1);
  assert.equal(themes.THEME_FORMAT, fixture.format);
  assert.equal(themes.THEME_VERSION, fixture.themeVersion);
  const l = fixture.limits;
  assert.deepEqual(themes.THEME_LIMITS, {
    maxFileBytes: l.maxFileBytes, maxDepth: l.maxDepth, maxNameLength: l.maxNameLength,
    maxAuthorLength: l.maxAuthorLength, maxWebCssBytes: l.maxWebCssBytes,
  });
  assert.deepEqual(themes.TEXT_SCALE_RANGE, l.textScale);
  assert.deepEqual(themes.CORNER_SCALE_RANGE, l.cornerScale);
  assert.deepEqual([...themes.THEME_CHROMES], l.chrome.values);
  assert.equal(themes.DEFAULT_CHROME, l.chrome.default);
  assert.deepEqual([...themes.THEME_DEPTHS], l.depth.values);
  assert.equal(themes.DEFAULT_DEPTH, l.depth.default);
});

test("inks, floors, ladders and key lists match the shared file", () => {
  assert.deepEqual(themes.THEME_INKS, fixture.inks);
  assert.equal(themes.TEXT_CONTRAST_FLOOR, fixture.floors.text);
  assert.equal(themes.UI_CONTRAST_FLOOR, fixture.floors.ui);
  assert.deepEqual(themes.SURFACE_TEXT_FLOORS, fixture.floors.surfaces);
  assert.deepEqual([...themes.OLED_LADDER], fixture.ladders.oled);
  assert.deepEqual([...themes.TINTED_BRIGHTNESS], fixture.ladders.tintedBrightness);
  assert.equal(themes.ACCENT_BRIGHT_MIX_STEPS, fixture.accentBrightMixSteps);
  assert.deepEqual([...themes.OPTIONAL_COLOR_KEYS], fixture.colorKeys.optional);
  assert.deepEqual([...themes.FIXED_COLOR_KEYS], fixture.colorKeys.fixed);
  assert.deepEqual([...themes.TOP_LEVEL_KEYS], fixture.topLevelKeys);
});

test("contrast, mixing and the tinted ladder give the shared numbers", () => {
  for (const v of fixture.contrastVectors) {
    const got = themes.contrastRatio(themes.parseHexColor(v.a), themes.parseHexColor(v.b));
    assert.ok(Math.abs(got - v.ratio) < 0.0001, `${v.a} on ${v.b}: ${got} want ${v.ratio}`);
  }
  for (const v of fixture.mixVectors) {
    const got = themes.hexColor(themes.mixToward(themes.parseHexColor(v.color), v.toward === "white", v.steps));
    assert.equal(got, v.result, `${v.color} toward ${v.toward} by ${v.steps}`);
  }
  for (const v of fixture.tintVectors) {
    assert.equal(themes.hexColor(themes.tintedDark(themes.parseHexColor(v.accent), v.brightness)), v.result,
      `${v.accent} at ${v.brightness}`);
  }
});

test("every built in accent makes a theme that passes with no notes, on both backgrounds", () => {
  for (const accent of fixture.builtInAccents) {
    for (const chrome of fixture.limits.chrome.values) {
      const result = themes.validateTheme(JSON.stringify({ format: fixture.format, version: 1, name: accent.id,
        chrome, colors: { accent: accent.base, accentBright: accent.bright } }));
      assert.equal(result.ok, true, `${accent.id} ${chrome}`);
      assert.deepEqual(result.notes, [], `${accent.id} ${chrome}`);
      assert.equal(result.theme.colors.accent, accent.base);
      assert.equal(result.theme.colors.accentBright, accent.bright);
    }
  }
});

test("every theme case reads, corrects and notes exactly as the shared file says", () => {
  for (const c of fixture.cases) {
    const result = readCase(c);
    if (c.expect.refused) {
      assert.equal(result.ok, false, `${c.name}: should be refused`);
      assert.equal(result.refusal, c.expect.refused, c.name);
      continue;
    }
    assert.equal(result.ok, true, `${c.name}: refused as ${result.refusal}`);
    const got = plainTheme(result.theme);
    if (c.expect.webCssLength !== undefined) {
      assert.equal(got.webCss?.length, c.expect.webCssLength, `${c.name}: web styles length`);
      delete got.webCss;
    }
    assert.deepEqual(got, c.expect.theme, c.name);
    assert.deepEqual(plainNotes(result.notes), c.expect.notes, `${c.name}: notes`);
    if (c.expect.canonical) assert.equal(themes.encodeTheme(result.theme), c.expect.canonical, `${c.name}: canonical`);
  }
});

test("a theme written out by VortX stays under the file cap and reads back unchanged with no notes", () => {
  for (const c of fixture.cases) {
    if (c.expect.refused) continue;
    const first = readCase(c);
    const written = themes.encodeTheme(first.theme);
    assert.ok(Buffer.byteLength(written, "utf8") <= fixture.limits.maxFileBytes, `${c.name}: written out within the file cap`);
    const again = themes.validateTheme(written);
    assert.equal(again.ok, true, c.name);
    assert.deepEqual(plainTheme(again.theme), plainTheme(first.theme), c.name);
    assert.deepEqual(again.notes, [], `${c.name}: no notes the second time`);
  }
});

test("the web styles cleaner allowlists match the shared file", () => {
  assert.deepEqual([...css.ALLOWED_AT_RULES], fixture.css.allowedAtRules);
  assert.deepEqual([...css.ALLOWED_FUNCTIONS], fixture.css.allowedFunctions);
  assert.deepEqual([...css.ALLOWED_DATA_IMAGES], fixture.css.allowedDataImages);
  assert.deepEqual([...css.WEB_CSS_NOTE_ORDER], fixture.css.noteOrder);
});

test("every web styles case cleans exactly as the shared file says, and cleaning twice changes nothing", () => {
  for (const c of fixture.css.cases) {
    const result = css.sanitizeWebCss(c.input);
    assert.equal(result.css, c.output, c.name);
    assert.deepEqual(result.notes, c.notes, `${c.name}: notes`);
    const again = css.sanitizeWebCss(result.css);
    assert.equal(again.css, result.css, `${c.name}: idempotent`);
  }
});

test("cleaned web styles never load anything or break out of a style element", () => {
  for (const c of fixture.css.cases) {
    const out = css.sanitizeWebCss(c.input).css;
    assert.ok(!out.includes("<"), `${c.name}: no raw <`);
    // Links and quoted text, read left to right the way CSS does: a quote opens text, url( opens a link.
    const pieces = /url\(\s*(["'])(.*?)\1\s*\)|url\(\s*([^)\s]*)\s*\)|"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'/gi;
    for (const m of out.matchAll(pieces)) {
      const link = m[2] ?? m[3];
      if (link !== undefined) assert.match(link, /^data:image\//i, `${c.name}: only built in images`);
    }
    // Outside the kept images and quoted text, nothing can load or run.
    const bare = out.replace(pieces, "");
    assert.doesNotMatch(bare, /@import/i, c.name);
    assert.ok(!bare.includes("\\"), `${c.name}: no escapes outside quotes`);
    assert.doesNotMatch(bare, /(image-set|expression|attr|src|image|element)\(/i, c.name);
  }
});

test("every note and refusal has its words, the same words as Apple and Android", () => {
  const copy = fixture.copy;
  assert.equal(themes.UNTITLED_THEME_NAME, copy.untitledName);
  for (const [code, text] of Object.entries(copy.refusals)) assert.equal(themes.refusalMessage(code), text, code);
  for (const [code, template] of Object.entries(copy.notes)) {
    if (template.includes("{field}")) {
      for (const [field, label] of Object.entries(copy.fields)) {
        assert.equal(themes.noteMessage({ code, field }), template.replace("{field}", label), `${code} ${field}`);
      }
    } else {
      assert.equal(themes.noteMessage({ code, field: null }), template, code);
    }
  }
  const all = JSON.stringify(copy);
  assert.ok(!/[\u2013\u2014]/.test(all), "no long dashes in the words");
});
