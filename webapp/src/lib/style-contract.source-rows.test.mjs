import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

// Source contracts for the web source rows in app.css: long names wrap inside the row, the TORRENT badge and the
// Unavailable pill read at 4.5:1 or better, and at phone width a normal row drops its facts line the way the
// iPhone rows do (Compact rows keep it). These read the stylesheet; they do not render it.
const css = readFileSync(new URL('../styles/app.css', import.meta.url), 'utf8')
  .replace(/\/\*[\s\S]*?\*\//g, '');

function rootColour(name) {
  const root = /^:root\s*\{([^}]+)\}/m.exec(css);
  assert.ok(root, 'Retain an explicit root palette');
  const declarations = [...root[1].matchAll(new RegExp(`${name}:\\s*(#[0-9a-f]{6})\\s*;`, 'gi'))];
  assert.equal(declarations.length, 1, `Keep one root value for ${name}`);
  return declarations[0][1].toLowerCase();
}

function cssRule(selector) {
  const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const matches = [...css.matchAll(new RegExp(`(?:^|\\})\\s*${escaped}\\s*\\{([^}]+)\\}`, 'g'))];
  assert.equal(matches.length, 1, `Keep one ${selector} rule`);
  return matches[0][1];
}

const channels = (hex) => hex.slice(1).match(/../g).map((pair) => parseInt(pair, 16));

function luminance(rgb) {
  const [red, green, blue] = rgb.map((value) => {
    const component = value / 255;
    return component <= 0.04045 ? component / 12.92 : ((component + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * red + 0.7152 * green + 0.0722 * blue;
}

function contrast(a, b) {
  const la = luminance(a);
  const lb = luminance(b);
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
}

/** The colour a rule's `color: var(--x)` resolves to on the root palette. */
function textColour(rule) {
  const match = /(?:^|;)\s*color:\s*var\((--[a-z0-9-]+)\)\s*;/.exec(rule);
  assert.ok(match, 'The text colour is a root palette token');
  return channels(rootColour(match[1]));
}

test('long release names and descriptions wrap inside the row instead of widening it', () => {
  const text = cssRule('.stream-text');
  assert.match(text, /min-width:\s*0;/);
  assert.match(text, /overflow-wrap:\s*anywhere;/);
});

test('the TORRENT badge reads at 4.5:1 or better on the row and on its hover', () => {
  const badge = cssRule('.badge-torrent');
  const fill = /background:\s*rgba\((\d+),\s*(\d+),\s*(\d+),\s*([0-9.]+)\)\s*;/.exec(badge);
  assert.ok(fill, 'The badge keeps its translucent red fill');
  const [red, green, blue, alpha] = fill.slice(1).map(Number);
  const ink = textColour(badge);
  for (const surface of ['--surface', '--surface-2']) {
    const under = channels(rootColour(surface));
    const shown = [red, green, blue].map((value, i) => Math.round(alpha * value + (1 - alpha) * under[i]));
    const ratio = contrast(ink, shown);
    assert.ok(ratio >= 4.5, `TORRENT on ${surface}: ${ratio.toFixed(2)}:1`);
  }
});

test('the Unavailable pill reads at 4.5:1 or better on its pill', () => {
  const ratio = contrast(textColour(cssRule('.qtag-dead')), channels(rootColour('--surface-3')));
  assert.ok(ratio >= 4.5, `Unavailable on --surface-3: ${ratio.toFixed(2)}:1`);
});

test('at phone width a normal row drops its facts line and a Compact row keeps it', () => {
  const blocks = [...css.matchAll(/@media\s*\(max-width:\s*760px\)\s*\{([\s\S]*?\})\s*\}/g)].map((m) => m[1]);
  const rule = blocks.map((block) => /\.stream:not\(\.stream-compact\)\s+\.stream-facts\s*\{([^}]+)\}/.exec(block))
    .find(Boolean);
  assert.ok(rule, 'A phone-width rule scoped to rows that are not Compact');
  assert.match(rule[1], /display:\s*none;/);
});

test("shortlist settings wrap at phone width and keep touch, remote and reduced motion affordances", () => {
  assert.match(cssRule(".source-shortlist"), /overflow-wrap:\s*anywhere;/);
  assert.match(cssRule(".shortlist-settings"), /grid-template-columns:\s*repeat\(auto-fit,\s*minmax\(min\(100%,/);
  const chip = cssRule(".source-shortlist .chip");
  assert.match(chip,/min-width:\s*44px;/);
  assert.match(chip,/min-height:\s*44px;/);
  assert.match(cssRule(".source-shortlist .chip:focus-visible"),/outline:\s*3px solid var\(--text\)/);
  assert.match(css,/@media\s*\(prefers-reduced-motion:\s*reduce\)\s*\{\s*\.source-shortlist \.chip\s*\{[^}]*transition:\s*none/);
});
