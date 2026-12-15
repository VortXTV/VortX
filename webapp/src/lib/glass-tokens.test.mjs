import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';

// Parity contract between the shared glass tokens (docs/design/glass-tokens.json) and this stylesheet.
// Check the pane fill and local ink protection separately. Rendering still needs a visual pass.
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
function scrimOver(alpha, scrim = rgb(tokens.color.scrim)) {
  const backdrop = rgb(tokens.legibility.worstBackdrop);
  return scrim.map((value, index) => alpha * value + (1 - alpha) * backdrop[index]);
}

function smallestLegibleAlpha(ink, scrim) {
  let alpha = 0;
  while (contrast(scrimOver(alpha, scrim), ink) < tokens.legibility.minimumRatio) alpha += 0.0005;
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
  const { fill, blurPx, saturate } = tokens.platform.web.tabBar;
  assert.equal(tokens.color.scrim, '#000000');
  assert.deepEqual(fill, [217, 119, 6, 0.1]);
  assert.equal(rootValue('--glass-fill'), 'var(--accent-glass)');
  const settings = readFileSync(new URL('./settings.ts', import.meta.url), 'utf8');
  assert.ok(settings.includes('setProperty("--accent-glass", hexToRgba(accent.base, 0.10))'));
  assert.equal(rootValue('--accent-glass'), 'rgba(' + fill.join(', ') + ')');
  assert.equal(rootValue('--glass-nav'), 'blur(' + blurPx + 'px) saturate(' + saturate + ')');
  assert.match(body, /background:\s*var\(--glass-fill\);/);
  assert.match(body, /backdrop-filter:\s*var\(--glass-nav\);/);
  assert.match(body, /-webkit-backdrop-filter:\s*var\(--glass-nav\);/);
  const phone = /@media \(max-width: 760px\)\s*\{\s*\.tabbar\s*\{([^}]+)\}/.exec(css);
  assert.ok(phone, 'Keep the mobile tab layout');
  assert.doesNotMatch(phone[1], /background/, 'Phone inherits the shared tint');
});

test('the ink floors protect text on a neutral black surround', () => {
  const floors = tokens.legibility.floor;
  const cases = [
    ['white', [255, 255, 255]],
    ['inkPrimary', rgb(tokens.color.inkPrimary)],
    ['inkSecondaryWeb', rgb(tokens.platform.web.inkSecondary)],
  ];
  for (const [name, ink] of cases) {
    const measured = smallestLegibleAlpha(ink, rgb(tokens.color.scrim));
    assert.ok(contrast(scrimOver(floors[name]), ink) >= tokens.legibility.minimumRatio, name);
    assert.ok(Math.abs(measured - floors[name]) <= 0.002, `${name} floor ${floors[name]} vs measured ${measured}`);
  }
});

test('one profile tint serves controls, menus, dialogs, fields and notices', () => {
  const { liquidTint, tintAlpha } = tokens.legibility;
  const chat = { partyChat: 0.65, partyChatControl: 0.80 };
  assert.equal(tokens.alpha.partyChatControl, chat.partyChatControl);
  for (const group of [tokens.alpha, liquidTint, tintAlpha]) {
    for (const [name, value] of Object.entries(group)) {
      if (name !== 'about') assert.equal(value, chat[name] ?? 0.1, name);
    }
  }
  for (const selector of ['.brandbar', '.btn-primary', '.field', '.settings-select', '.search-suggest',
    '.ctx-menu', '.pl-menu', '.pl-earbar', '.pl-still-card', '.pl-notice', '.pl-icon', '.pl-skipseg-cancel',
    '.pl-timing-notice', '.native-transport button', '#source-badge-chooser', '.discover-preview-panel']) {
    assert.match(rule(selector), /background:\s*var\(--glass-fill\);/, selector);
  }
  for (const selector of ['.tab.active', '.profile-chip.selected', '.seg.selected', '.pl-still-go']) {
    assert.doesNotMatch(rule(selector), /background:|var\(--on-accent/);
    assert.match(rule(selector), /var\(--glass-active\)/);
  }
  const live = readFileSync(new URL('../styles/live.css', import.meta.url), 'utf8');
  for (const selector of ['live-fav', 'live-remind', 'live-number', 'live-banner']) {
    assert.match(live, new RegExp('\\.' + selector + '\\s*\\{[^}]*background:\\s*var\\(--glass-fill\\);'));
  }
  const tv = readFileSync(new URL('../styles/tv.css', import.meta.url), 'utf8');
  assert.match(tv, /\.tv \.tab:focus\s*\{[^}]*outline: 3px solid var\(--accent-bright\)/);
  assert.match(tv, /\.tv \.tab\.active:focus\s*\{[^}]*var\(--glass-active\)/);
  for (const [path, name] of [['./playerControls.ts', 'pl-rate-pill'], ['../views/detail.ts', 'pl-source-note']]) {
    const source = readFileSync(new URL(path, import.meta.url), 'utf8');
    assert.ok(source.includes(name) && css.includes('.' + name));
    assert.doesNotMatch(source, /background:\s*["']?rgba\(/);
  }
});

test('nested controls share their panel tint, including selected and disabled states', () => {
  const nested = /:is\((\.surface-card,[^{}]+)\)\s*:is\((\.btn-primary,[^{}]+)\)\s*\{([^{}]+)\}/.exec(css);
  assert.ok(nested);
  assert.match(css, /\.stream-panel \.source-return\s*\{\s*background:\s*var\(--glass-scrim\);/);
  assert.equal(rootValue('--glass-scrim'), 'transparent');
  const [, panels, controls, declarations] = nested;
  for (const panel of ['.surface-card', '.discover-preview-panel', '.pl-menu', '#source-badge-chooser', '.live-banner']) {
    assert.ok(panels.split(/,\s*/).includes(panel), panel);
  }
  for (const control of ['.field', '.btn-primary', '.chip', '.settings-select', '.segmented', '.stream', '.live-remind']) {
    assert.ok(controls.split(/,\s*/).includes(control), control);
  }
  assert.match(declarations, /--glass-fill:\s*transparent;/);
  assert.match(declarations, /--glass-blur:\s*none;/);
});

test('bright footage gets local ink protection and system contrast modes get solid panes', () => {
  const { minimumRatio } = tokens.legibility;
  for (const ink of ['--text', '--muted', '--accent-bright']) {
    const color = rgb(rootValue(ink));
    assert.ok(contrast(scrimOver(0.1), color) < minimumRatio, 'The tint alone is insufficient');
    assert.ok(contrast([0, 0, 0], color) >= minimumRatio, ink);
  }
  assert.match(rootValue('--glass-ink'), /-1px 0 0 #000, 1px 0 0 #000, 0 -1px 0 #000, 0 1px 0 #000/);
  assert.match(rootValue('--glass-glyph'), /drop-shadow\([^)]*#000\)/);
  assert.match(css, /\.pl-stage button,[^{}]+\{\s*text-shadow: var\(--glass-ink\)/);
  assert.match(css, /\.pl-stage \.ico,[^{}]+\{\s*filter: var\(--glass-glyph\)/);
  assert.match(css, /:root\[data-perf="reduced"\]\s*\{[^}]*--glass-blur: none;/);
  const fallback = /@media \(prefers-reduced-transparency: reduce\), \(prefers-contrast: more\), \(forced-colors: active\)\s*\{\s*:root\s*\{([^}]+)/.exec(css);
  assert.ok(fallback);
  assert.match(fallback[1], /--glass-fill: var\(--bg\);/);
  for (const name of ['blur', 'menu', 'nav']) assert.ok(fallback[1].includes('--glass-' + name + ': none;'));
});

test('every role cap names a real tier', () => {
  for (const [role, tier] of Object.entries(tokens.roleCaps)) {
    assert.ok(tokens.tiers.includes(tier), `${role} -> ${tier}`);
  }
});
