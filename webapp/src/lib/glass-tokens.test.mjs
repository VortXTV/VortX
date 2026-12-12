import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

// Parity contract between the shared glass tokens (docs/design/glass-tokens.json) and this stylesheet.
// It proves the web values match the shared file and that the liquid tints clear the legibility floor.
// It does not measure browser rendering or blur cost; the web glass rendering is unchanged by this test.
const tokens = JSON.parse(readFileSync(new URL('../../../docs/design/glass-tokens.json', import.meta.url), 'utf8'));
const css = readFileSync(new URL('../styles/app.css', import.meta.url), 'utf8').replace(/\/\*[\s\S]*?\*\//g, '');

function rootValue(name) {
  const root = /^:root\s*\{([^}]+)\}/m.exec(css);
  assert.ok(root, 'Retain an explicit root palette');
  const found = [...root[1].matchAll(new RegExp(`${name}:\\s*([^;]+);`, 'g'))];
  assert.equal(found.length, 1, `Keep one root value for ${name}`);
  return found[0][1].trim().toLowerCase();
}

function rule(selector) {
  const match = new RegExp(`^${selector.replace('.', '\\.')}\\s*\\{([^}]+)\\}`, 'm').exec(css);
  assert.ok(match, `Keep the ${selector} rule`);
  return match[1];
}

function channel(value) {
  const unit = value / 255;
  return unit <= 0.04045 ? unit / 12.92 : ((unit + 0.055) / 1.055) ** 2.4;
}

function luminance([red, green, blue]) {
  return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue);
}

function rgb(hex) {
  return hex.slice(1).match(/../g).map((pair) => parseInt(pair, 16));
}

function contrast(a, b) {
  const [light, dark] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (light + 0.05) / (dark + 0.05);
}

// The scrim at `alpha` composited over the worst-case backdrop.
function scrimOver(alpha) {
  const scrim = rgb(tokens.color.scrim);
  const backdrop = rgb(tokens.legibility.worstBackdrop);
  return scrim.map((value, index) => alpha * value + (1 - alpha) * backdrop[index]);
}

function smallestLegibleAlpha(ink) {
  let alpha = 0;
  while (contrast(scrimOver(alpha), ink) < tokens.legibility.minimumRatio) alpha += 0.0005;
  return alpha;
}

test('web ink and radii match the shared glass tokens', () => {
  assert.equal(rootValue('--text'), tokens.color.inkPrimary.toLowerCase());
  assert.equal(rootValue('--muted'), tokens.platform.web.inkSecondary.toLowerCase());
  for (const [name, value] of Object.entries(tokens.radius)) {
    assert.equal(rootValue(`--radius-${name}`), `${value}px`, `--radius-${name}`);
  }
  assert.equal(rootValue('--radius-pill'), `${tokens.platform.web.radiusPill}px`);
});

test('the web tab bar glass matches the shared tokens', () => {
  const body = rule('.tabbar');
  const [red, green, blue, alpha] = tokens.platform.web.tabBar.fill;
  assert.match(body, new RegExp(`background:\\s*rgba\\(${red},\\s*${green},\\s*${blue},\\s*${alpha}\\);`));
  const { blurPx, saturate } = tokens.platform.web.tabBar;
  assert.match(body, new RegExp(`backdrop-filter:\\s*blur\\(${blurPx}px\\)\\s*saturate\\(${saturate}\\);`));
});

test('the legibility floors are the real 4.5:1 thresholds over a white backdrop', () => {
  const floors = tokens.legibility.floor;
  const cases = [
    ['white', [255, 255, 255]],
    ['inkPrimary', rgb(tokens.color.inkPrimary)],
    ['inkSecondaryWeb', rgb(tokens.platform.web.inkSecondary)],
  ];
  for (const [name, ink] of cases) {
    const measured = smallestLegibleAlpha(ink);
    assert.ok(Math.abs(measured - floors[name]) <= 0.002, `${name} floor ${floors[name]} vs measured ${measured}`);
  }
});

test('liquid tints clear the contrast floor for the ink they carry', () => {
  const { primary, secondary } = tokens.legibility.liquidTint;
  const ratio = tokens.legibility.minimumRatio;
  assert.ok(contrast(scrimOver(primary), rgb(tokens.color.inkPrimary)) >= ratio, 'primary ink on the primary tint');
  assert.ok(contrast(scrimOver(secondary), rgb(tokens.platform.web.inkSecondary)) >= ratio, 'secondary ink on the secondary tint');
  assert.ok(primary >= tokens.legibility.floor.inkPrimary);
  assert.ok(secondary >= tokens.legibility.floor.inkSecondaryWeb);
});

test('every role cap names a real tier', () => {
  for (const [role, tier] of Object.entries(tokens.roleCaps)) {
    assert.ok(tokens.tiers.includes(tier), `${role} -> ${tier}`);
  }
});
