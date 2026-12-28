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
  const match = new RegExp(`^${selector.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\s*\\{([^}]+)\\}`, 'm').exec(css);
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
  assert.deepEqual(fill, [217, 119, 6, tokens.alpha.navigation]);
  assert.equal(rootValue('--glass-fill'), 'var(--accent-glass)');
  const settings = readFileSync(new URL('./settings.ts', import.meta.url), 'utf8');
  assert.ok(settings.includes('setProperty("--accent-glass", hexToRgba(accent.base, 0.10))'));
  assert.equal(rootValue('--accent-navigation'), 'rgba(' + fill.join(', ') + ')');
  assert.equal(rootValue('--glass-nav'), 'blur(' + blurPx + 'px) saturate(' + saturate + ')');
  assert.match(body, /background:\s*var\(--glass-navigation\);/);
  assert.match(body, /backdrop-filter:\s*var\(--glass-nav\);/);
  assert.match(body, /-webkit-backdrop-filter:\s*var\(--glass-nav\);/);
  const phone = /@media \(max-width: 760px\)\s*\{\s*\.tabbar\s*\{([^}]+)\}/.exec(css);
  assert.ok(phone, 'Keep the mobile tab layout');
  // A forced single row clips the last destinations at the largest app text size.
  assert.match(body, /width: max-content;/);
  assert.match(rule('.tab'), /flex-wrap: wrap;/);
  assert.match(phone[1], /width: auto;/);
  assert.doesNotMatch(phone[1], /background/, 'Phone inherits the shared tint');
});

test('settings choices sit on the current canvas, with independent focus and selection', () => {
  const shell = readFileSync(new URL('../main.ts', import.meta.url), 'utf8');
  assert.match(shell, /classList\.toggle\("settings-open", route\.name === "settings"\)/);
  assert.match(rule('#app.settings-open'), /background: var\(--bg\);/);
  assert.match(rule('.settings-card'), /background: var\(--bg\);/);
  assert.equal(rootValue('--accent-choice'), 'rgba(217, 119, 6, 0.5)');
  assert.equal(rootValue('--glass-choice'), 'var(--accent-choice)');
  assert.match(css, /\.settings-page \.profile-chip:not\(\.selected\):enabled[^{]+\.settings-page \.profile-editor \.field[^{]+\{[^}]*background: var\(--glass-choice\);[^}]*color: var\(--glass-choice-ink\);/);
  assert.match(rule('.avatar-swatch.selected'), /background: var\(--glass-selected\);/);
  assert.doesNotMatch(rule('.profile-chip'), /transition:[^;]*background/, 'fill must keep up with the ink');
  assert.match(rule('.profile-chip:disabled'), /cursor: default;/);
  assert.match(rule('.profile-name'), /overflow-wrap: anywhere;/);
  assert.match(rule('.settings-row-control'), /max-width: 100%;/);
  assert.match(rule('.board-unhide[aria-pressed="false"]:enabled'), /background: var\(--glass-choice\);/);
  assert.match(rule('.board-unhide[aria-pressed="true"]'), /color: var\(--glass-selected-ink\);/);
  assert.match(css, /\.settings-page button:focus[^{]+\{[^}]*outline: 3px solid var\(--text\);/);
  assert.match(css, /@media \(prefers-reduced-transparency: reduce\)[^{]+\{\s*:root\s*\{[^}]*--glass-choice: var\(--bg\);[^}]*--glass-choice-ink: var\(--text\);/);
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

test('player panels keep text readable over a white frame and go solid with reduced transparency', () => {
  assert.equal(rootValue('--glass-player-panel'), 'rgba(0, 0, 0, 0.6)');
  assert.match(css, /@media \(prefers-reduced-transparency: reduce\)[^{]+\{\s*:root\s*\{[^}]*--glass-player-panel: var\(--bg\);/);
  const whiteFrame = scrimOver(tokens.alpha.playerPanel);
  for (const ink of [rootValue('--text'), '#eeeeee']) assert.ok(contrast(whiteFrame, rgb(ink)) >= 4.5);
  assert.match(rule('.pl-menu'), /--muted: #eeeeee;/);
});

test('glass tint follows the role, with ordinary panels and fields staying light', () => {
  const roles = { partyChat: 0.65, partyChatControl: 0.80, navigation: 0.24, source: 0.24, playerControl: 0.22,
    chipSelected: 0.84, primary: 0.94, playerPanel: 0.60, episodeShade: 0.64,
    seekBuffered: 0.78, seekRemaining: 0.52, seekSegment: 0.90 };
  for (const [name, value] of Object.entries(roles)) assert.equal(tokens.alpha[name], value, name);
  for (const [name, value] of Object.entries(tokens.alpha)) assert.equal(value, roles[name] ?? 0.1, name);
  for (const group of [tokens.legibility.liquidTint, tokens.legibility.tintAlpha]) {
    for (const [name, value] of Object.entries(group)) if (name !== 'about') assert.equal(value, 0.1, name);
  }
  for (const [role, [property, alpha]] of Object.entries({
    fill: ['glass', tokens.alpha.panel], navigation: ['navigation', roles.navigation],
    source: ['source', roles.source], player: ['tint', roles.playerControl],
    primary: ['primary', roles.primary], selected: ['selected', roles.chipSelected],
  })) {
    assert.equal(rootValue('--glass-' + role), 'var(--accent-' + property + ')');
    assert.equal(rootValue('--accent-' + property), 'rgba(217, 119, 6, ' + alpha + ')');
  }
  for (const [role, selectors] of Object.entries({
    fill: ['.field', '.settings-select', '.pl-notice',
      '.pl-timing-notice', '#source-badge-chooser', '.discover-preview-panel'],
    navigation: ['.brandbar', '.search-suggest', '.ctx-menu', '.back', '.pl-back', '.player-close'],
    'player-panel': ['.pl-earbar', '.pl-still-card', '.pl-menu'],
    player: ['.pl-icon', '.pl-skipseg-cancel', '.native-transport button', '.player-speed'],
    source: ['.quality-variant', '.stream', '.source-return'],
    primary: ['.btn-primary', '.pl-stage .pl-still-go', '.pl-stage .pl-skipseg, .pl-stage .pl-next'],
    selected: ['.tab.active', '.profile-chip.selected', '.seg.selected', '.pl-menu-item.is-active', '.pl-stage .pl-stay'],
  })) {
    for (const selector of selectors) {
      const body = rule(selector);
      assert.ok(body.includes('background: var(--glass-' + role + ');'), selector);
      if (role === 'selected' || role === 'primary') {
        assert.ok(body.includes('color: var(--glass-' + role + '-ink);'), selector);
        assert.ok(body.includes('text-shadow: none;'), selector);
      }
    }
  }
  assert.match(css, /\.btn-chip\.selected, \.chip\.selected[^{]*\{[^}]*background: var\(--glass-selected\);[^}]*color: var\(--glass-selected-ink\)/);
  assert.doesNotMatch(css, /\.tab\.active\s*\{[^}]*background:\s*transparent/);
  assert.doesNotMatch(rule('.btn-primary:hover'), /color:\s*var\(--text\)/);
  const live = readFileSync(new URL('../styles/live.css', import.meta.url), 'utf8');
  const liveView = readFileSync(new URL('../views/live.ts', import.meta.url), 'utf8');
  assert.match(liveView, /class="btn-primary"[^>]*data-action="live-watch"/);
  for (const selector of ['live-fav', 'live-remind', 'live-number', 'live-banner']) {
    assert.match(live, new RegExp('\\.' + selector + '\\s*\\{[^}]*background:\\s*var\\(--glass-fill\\);'));
  }
  const tv = readFileSync(new URL('../styles/tv.css', import.meta.url), 'utf8');
  assert.match(tv, /\.tv \.tab:focus\s*\{[^}]*outline: 3px solid var\(--accent-bright\)/);
  assert.match(tv, /\.tv \.tab\.active:focus\s*\{[^}]*color: var\(--glass-selected-ink\);[^}]*var\(--glass-active\)/);
  for (const [path, name] of [['./playerControls.ts', 'pl-rate-pill'], ['../views/detail.ts', 'pl-source-note']]) {
    const source = readFileSync(new URL(path, import.meta.url), 'utf8');
    assert.ok(source.includes(name) && css.includes('.' + name));
    assert.doesNotMatch(source, /background:\s*["']?rgba\(/);
  }
});

test('playback errors use a dark profile-tinted backing over even a white frame', () => {
  const panel = rule('.player-error:not(:empty), .pl-source-note, .stream-note.playback-failure');
  assert.match(panel, /background: linear-gradient\(rgba\(0, 0, 0, 0\.86\), rgba\(0, 0, 0, 0\.86\)\), var\(--glass-fill\)/);
  assert.match(panel, /color: #fff;/);
  assert.ok(contrast(scrimOver(0.86), [255, 255, 255]) >= 4.5);
});

test('the subtitle repair checkbox gets selected ink on both lines without an active class', () => {
  const repair = readFileSync(new URL('./playerControls.ts', import.meta.url), 'utf8');
  assert.match(repair, /class="pl-menu-item" data-action="player-legacy-rtl"\s+role="menuitemcheckbox" aria-checked=[^>]+>[^<]+<span class="pl-menu-detail">/);
  assert.match(css, /\.pl-menu-item\[aria-checked="true"\][^{]*\{[^}]*color: var\(--glass-selected-ink\);/);
  assert.match(css, /\.pl-menu-item\[aria-checked="true"\] \.pl-menu-detail[^{]*\{[^}]*color: inherit;/);
  assert.match(rule('.pl-menu-detail'), /color: var\(--muted\);/);
});

test('ordinary nested controls share their panel tint, source actions and selections keep their own tint', () => {
  const nested = /:is\((\.surface-card,[^{}]+)\)\s*:is\((\.btn-primary,[^{}]+)\)\s*\{([^{}]+)\}/.exec(css);
  assert.ok(nested);
  assert.match(css, /\.stream-panel \.chip[^{]*\{[^}]*background: var\(--glass-source\);/);
  assert.match(rule('.stream-name'), /text-shadow: var\(--glass-ink\);/);
  assert.match(rule('.quality-eyebrow'), /color: var\(--text\);/);
  assert.match(css, /\.source-tools > \.muted[^{]*\{[^}]*color: var\(--text\);/);
  assert.match(css, /\.chip\[aria-pressed="true"\][^{]*\{[^}]*background: var\(--glass-selected\);/);
  assert.doesNotMatch(rule('.stream'), /backdrop-filter/);
  assert.equal(rootValue('--glass-scrim'), 'transparent');
  const [, panels, controls, declarations] = nested;
  for (const panel of ['.surface-card', '.discover-preview-panel', '.pl-menu', '#source-badge-chooser', '.live-banner']) {
    assert.ok(panels.split(/,\s*/).includes(panel), panel);
  }
  for (const control of ['.field', '.chip', '.settings-select', '.segmented', '.live-remind']) {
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
  for (const role of ['source', 'navigation', 'player', 'episode-shade']) {
    assert.ok(fallback[1].includes('--glass-' + role + ': var(--bg);'), role);
  }
  for (const role of ['primary', 'selected']) {
    assert.ok(fallback[1].includes('--glass-' + role + ': var(--accent);'), role);
    assert.ok(fallback[1].includes('--glass-' + role + '-ink: var(--on-accent);'), role);
  }
  for (const name of ['blur', 'menu', 'nav']) assert.ok(fallback[1].includes('--glass-' + name + ': none;'));
});

test('every role cap names a real tier', () => {
  for (const [role, tier] of Object.entries(tokens.roleCaps)) {
    assert.ok(tokens.tiers.includes(tier), `${role} -> ${tier}`);
  }
});

test('player controls float individually and keep actions reachable on narrow screens', () => {
  const player = readFileSync(new URL('./playerControls.ts', import.meta.url), 'utf8');
  assert.doesNotMatch(css + player, /pl-(?:top|bottom)tint/);
  for (const selector of ['.pl-bottom', '.pl-bar']) {
    assert.doesNotMatch(rule(selector), /background|backdrop-filter|box-shadow/);
  }
  assert.match(rule('.pl-icon'), /min-width: 44px;/);
  assert.match(rule('.pl-icon'), /min-height: 44px;/);
  assert.match(rule('.pl-bar'), /overflow-x: auto;/);
  // A fixed bottom offset can put Skip on top of the scrubber when the bar scrolls.
  assert.match(rule('.pl-stage'), /grid-template-rows: auto minmax\(0, 1fr\) auto auto;/);
  assert.match(rule('.pl-corner'), /grid-row: 3;/);
  assert.match(rule('.pl-bottom'), /grid-row: 4;/);
  assert.doesNotMatch(rule('.pl-corner'), /bottom:/);
  assert.match(css, /\.pl-stay, \.pl-skipseg, \.pl-next\s*\{[^}]*min-height: 44px;/);
  assert.match(css, /\.pl-stage\.pl-hidden \.pl-corner\.up-next,[^{]*\{[^}]*pointer-events: auto/);
  assert.doesNotMatch(css, /\.pl-time[^{]*\{[^}]*background: var\(--glass-fill\)/);
});

test('the episode title shade is scoped to the actual text over the artwork', () => {
  const detail = readFileSync(new URL('../views/detail.ts', import.meta.url), 'utf8');
  assert.match(detail, /detail-titleblock.*episode.*episode-caption/);
  assert.equal(rootValue('--glass-episode-shade'), 'rgba(0, 0, 0, ' + tokens.alpha.episodeShade + ')');
  assert.match(rule('.episode-caption::before'), /var\(--glass-episode-shade\)/);
  assert.ok(contrast(scrimOver(tokens.alpha.episodeShade), rgb(tokens.color.inkPrimary)) >= tokens.legibility.minimumRatio);
});

test('seek layers and thumb keep a local contrast edge on bright or dark frames', () => {
  const { seekBuffered, seekRemaining, seekSegment } = tokens.alpha;
  assert.equal(rootValue('--seek-buffered'), 'rgba(255, 255, 255, ' + seekBuffered + ')');
  assert.equal(rootValue('--seek-remaining'), 'rgba(255, 255, 255, ' + seekRemaining + ')');
  assert.equal(rootValue('--accent-segment'), 'rgba(217, 119, 6, ' + seekSegment + ')');
  assert.match(rule('.pl-seek-track'), /background: var\(--seek-remaining\);[^}]*1px #000, var\(--glass-lift\)/);
  assert.match(rule('.pl-seek-buffered'), /background: var\(--seek-buffered\);[^}]*inset -2px 0 #000/);
  assert.match(rule('.pl-seek-played'), /background: var\(--accent-bright\);/);
  assert.match(rule('.pl-seek-tip'), /background: var\(--seek-segment\);[^}]*color: var\(--seek-segment-ink\);/);
  const thumb = rule('.pl-seek-handle');
  assert.match(thumb, /background: #fff;/);
  assert.match(thumb, /pointer-events: none;/);
  assert.match(thumb, /box-shadow: [^;]*#000/);
  assert.doesNotMatch(thumb, /scale\(0\)/);
  for (const sample of [0, 255]) {
    const over = (a, value) => a * 255 + (1 - a) * value;
    const remaining = over(seekRemaining, sample);
    const buffered = over(seekBuffered, remaining);
    for (const value of [remaining, buffered, 255]) {
      assert.ok(contrast([value, value, value], [0, 0, 0]) >= 3, 'track, buffer edge and thumb');
    }
  }
});

test('buttons have one subtle downward lift and focus rings retain their space', () => {
  assert.match(rootValue('--glass-lift'), /^0 [1-4]px [3-8]px -?\d+px rgba\(0, 0, 0, 0\.\d+\)$/);
  for (const selector of ['button', '.btn-primary', '.btn-chip, .chip', '.pl-icon', '.stream', '.back',
    '.pl-stay, .pl-skipseg, .pl-next']) {
    assert.equal(rule(selector).split('var(--glass-lift)').length, 2, selector);
  }
  assert.match(rule('.pl-bar'), /padding: 7px;/);
  assert.doesNotMatch(rule('.pl-bar'), /margin: 0 -7px -7px;/);
  assert.doesNotMatch(rule('.btn-primary:hover'), /var\(--glow-accent\)/);
  assert.match(css, /\.hero-actions \.btn-primary[^{]*\{[^}]*backdrop-filter: var\(--glass-blur\)/);
  assert.match(rule('.pl-seek-track'), /overflow: visible;/);
});
