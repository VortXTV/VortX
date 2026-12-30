import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { test } from 'node:test';

// Subtitle timing contract: one set of constants, viewer copy and behaviour vectors shared by the
// Apple, Android and web apps. This runner checks that the two fixture files agree with themselves
// and with the rules they encode. Each platform reads the same fixtures from its own tests; the
// platform contract files named in the contract (and the surfaces that lost or keep strings) are read
// here too, so the Apple, Android and web copies cannot drift from the fixtures or from each other.
//
// Every oracle below is small arithmetic written from the conventions block of the vectors file, so
// a hand edit that breaks a vector fails here before any platform replays it.

const CONTRACT_PATH = 'scripts/tests/fixtures/subtitle-timing-contract.json';
const VECTORS_PATH = 'scripts/tests/fixtures/subtitle-timing-vectors.json';
const SELF_PATH = 'scripts/tests/subtitle-timing-parity.test.mjs';
const read = path => readFileSync(new URL(`../../${path}`, import.meta.url), 'utf8');

const contractText = read(CONTRACT_PATH);
const vectorsText = read(VECTORS_PATH);
const contract = JSON.parse(contractText);
const vectors = JSON.parse(vectorsText);
const C = Object.fromEntries(Object.entries(contract.constants).map(([name, entry]) => [name, entry.value]));
const copy = contract.copy;
const ratios = contract.frameRatios;
const ratioById = new Map(ratios.map(ratio => [ratio.id, ratio]));

const LONG_DASHES = new RegExp(`[${String.fromCodePoint(0x2012)}-${String.fromCodePoint(0x2015)}]`, 'u');
const ESCAPED_LONG_DASHES = /\\u201[2-5]/iu;
const MINUS_SIGN = String.fromCodePoint(0x2212);
const chars = text => [...text].length;

// ---- Section 5.6: names, units, reviewed values and the relations between them -------------------

// Values that mirror shipped engine or app code (or a reviewed decision). A change here is a
// behaviour change on every platform and must be deliberate.
const PINNED = {
  AUTO_TIMING_DEFAULT: true,
  HAND_STEP_FINE_S: 0.1,
  HAND_STEP_COARSE_S: 0.5,
  HAND_GRID_S: 0.1,
  HAND_MAX_ABS_S: 120,
  ALIGN_MAX_INPUT_BYTES: 1_048_576,
  REFERENCE_MIN_CUES: 8,
  REFERENCE_MAX_CUES: 1024,
  REFERENCE_WINDOW_END_MS: 1_080_000,
  SCORING_WINDOW_END_MS: 900_000,
  ALIGN_MIN_CONFIDENCE: 700,
  ALIGN_MIN_MATCHED: 8,
  ALIGN_MAX_MEDIAN_RESIDUAL_MS: 150,
  ALIGN_MAX_ABS_OFFSET_MS: 120_000,
  ALIGN_MAX_ABS_RATE_PPM: 50_000,
  ALIGN_MAX_WORK: 40_000_000,
  ALIGN_MAX_OUTPUT_CUES: 12_000,
  VIEWER_FILE_MAX_BYTES: 8_388_608,
  LINE_LIST_MAX_CUES: 12_000,
  MOUNT_BASES_PER_SUBTITLE: 8,
  ANDROID_MPV_RETAINED_FILES: 48,
  CUE_TIMELINE_MAX_MS: 604_800_000,
};
// Reasoned values that a later tune may change in the contract alone; only presence, unit and the
// relations below are checked for these.
const TUNABLE = [
  'NO_FIT_MIN_REFERENCE_CUES', 'AUTO_LARGE_SHIFT_MS', 'ATTEMPT_BUDGET_S', 'RATE_NEGLIGIBLE_PPM',
  'FOLD_MAX_SPREAD_MS', 'NOTICE_MIN_SHIFT_MS', 'NOTICE_SECONDS', 'FALLBACK_MAX_CANDIDATES',
  'FALLBACK_BUDGET_S', 'FALLBACK_EARLY_STOP_CONFIDENCE', 'LINE_REACTION_MS', 'LINE_WINDOW_S',
  'TWO_TAP_MAX_GAP_S', 'ANCHOR_MIN_GAP_S', 'RATIO_SNAP_PPM', 'MEMORY_MAX_ENTRIES',
  'WEB_MEMORY_MAX_ENTRIES', 'WEB_MAX_PER_LANGUAGE', 'WEB_MAX_TRACKS', 'STATUS_MAX_CHARS',
  'NOTICE_MAX_CHARS', 'ROW_LABEL_MAX_CHARS', 'ROW_DETAIL_MAX_CHARS',
];
const UNIT_BY_SUFFIX = [['_MS', 'ms'], ['_SECONDS', 's'], ['_S', 's'], ['_PPM', 'ppm'], ['_BYTES', 'bytes'], ['_CUES', 'cues'], ['_CHARS', 'chars']];

test('contract carries every named constant with its unit and reviewed value', () => {
  assert.equal(contract.schema, 'vortx.subtitle-timing.contract');
  assert.equal(contract.version, 1);
  const expected = [...Object.keys(PINNED), ...TUNABLE].sort();
  assert.deepEqual(Object.keys(contract.constants).sort(), expected, 'constant names');
  for (const [name, value] of Object.entries(PINNED)) assert.equal(C[name], value, name);
  for (const [name, entry] of Object.entries(contract.constants)) {
    assert.ok(['existing', 'new'].includes(entry.origin), `${name} origin`);
    assert.equal(typeof entry.note, 'string', `${name} note`);
    const suffix = UNIT_BY_SUFFIX.find(([end]) => name.endsWith(end));
    if (name === 'AUTO_TIMING_DEFAULT') {
      assert.equal(entry.unit, 'bool');
      assert.equal(typeof entry.value, 'boolean');
      continue;
    }
    assert.equal(entry.unit, suffix ? suffix[1] : 'count', `${name} unit`);
    assert.ok(Number.isFinite(entry.value) && entry.value > 0, `${name} is a positive number`);
    if (entry.unit !== 's') assert.ok(Number.isInteger(entry.value), `${name} is an integer`);
  }
});

test('constants keep the relations the behaviour depends on', () => {
  const grid = C.HAND_GRID_S;
  assert.equal(C.HAND_STEP_FINE_S, grid);
  assert.ok(Number.isInteger(Math.round(C.HAND_STEP_COARSE_S / grid * 1e9) / 1e9), 'coarse step on the grid');
  assert.equal(C.HAND_MAX_ABS_S * 1000, C.ALIGN_MAX_ABS_OFFSET_MS, 'hand bound equals the engine offset bound');
  assert.ok(C.SCORING_WINDOW_END_MS < C.REFERENCE_WINDOW_END_MS);
  assert.ok(C.REFERENCE_MIN_CUES <= C.ALIGN_MIN_MATCHED);
  assert.ok(C.REFERENCE_MIN_CUES < C.NO_FIT_MIN_REFERENCE_CUES && C.NO_FIT_MIN_REFERENCE_CUES <= C.REFERENCE_MAX_CUES);
  assert.ok(C.ALIGN_MIN_CONFIDENCE < C.FALLBACK_EARLY_STOP_CONFIDENCE && C.FALLBACK_EARLY_STOP_CONFIDENCE <= 1000);
  assert.ok(C.RATE_NEGLIGIBLE_PPM < C.RATIO_SNAP_PPM && C.RATIO_SNAP_PPM < C.ALIGN_MAX_ABS_RATE_PPM);
  assert.ok(C.NOTICE_MIN_SHIFT_MS < C.AUTO_LARGE_SHIFT_MS && C.AUTO_LARGE_SHIFT_MS <= C.ALIGN_MAX_ABS_OFFSET_MS);
  assert.ok(C.FOLD_MAX_SPREAD_MS < C.NOTICE_MIN_SHIFT_MS);
  assert.ok(C.LINE_REACTION_MS < C.TWO_TAP_MAX_GAP_S * 1000);
  assert.ok(C.ALIGN_MAX_INPUT_BYTES < C.VIEWER_FILE_MAX_BYTES);
  assert.ok(C.WEB_MEMORY_MAX_ENTRIES <= C.MEMORY_MAX_ENTRIES);
  assert.ok(C.WEB_MAX_PER_LANGUAGE <= C.WEB_MAX_TRACKS);
  assert.equal(C.MOUNT_BASES_PER_SUBTITLE, 2 + ratios.length, 'original, engine corrected and every ratio');
  assert.ok(C.ROW_LABEL_MAX_CHARS <= C.ROW_DETAIL_MAX_CHARS && C.ROW_DETAIL_MAX_CHARS <= C.STATUS_MAX_CHARS);
  assert.ok(C.STATUS_MAX_CHARS <= C.NOTICE_MAX_CHARS);
});

// ---- Frame rate ratios -----------------------------------------------------------------------------

const FPS = { '23.976': [24000, 1001], '24': [24, 1], '25': [25, 1] };

test('frame rate ratios are exact and match their labels', () => {
  assert.deepEqual(ratios.map(ratio => ratio.id),
    ['r25_23976', 'r23976_25', 'r24_23976', 'r23976_24', 'r25_24', 'r24_25']);
  for (const ratio of ratios) {
    const match = ratio.label.match(/^([\d.]+) to ([\d.]+) fps$/u);
    assert.ok(match, `${ratio.id} label shape`);
    const [from, to] = [FPS[match[1]], FPS[match[2]]];
    assert.ok(from && to, `${ratio.id} label rates`);
    assert.equal(ratio.id, `r${match[1].replace('.', '')}_${match[2].replace('.', '')}`, `${ratio.id} id follows label`);
    // Shown time = cue time x ratio; a subtitle timed for `from` fps is stretched by from/to.
    assert.equal(ratio.numerator * from[1] * to[0], ratio.denominator * from[0] * to[1], `${ratio.id} value`);
    assert.ok(Math.abs(ppmOf(ratio)) <= C.ALIGN_MAX_ABS_RATE_PPM, `${ratio.id} within the engine rate bound`);
    assert.ok(chars(ratio.label) <= C.ROW_LABEL_MAX_CHARS, `${ratio.id} label cap`);
  }
});

function ppmOf(ratio) {
  return (ratio.numerator / ratio.denominator - 1) * 1e6;
}

// ---- Section 5.10: viewer copy, caps, dash rule ----------------------------------------------------

const REQUIRED_COPY = {
  notice: ['N_CORRECTED', 'N_CORRECTED_RATE', 'N_COMMUNITY', 'N_HAND', 'N_RATIO', 'N_TOO_FAR', 'N_TAPS_APART',
    'N_NO_AUTO', 'N_RESTORE_FAILED', 'N_SUB_LIMIT', 'N_FILE_ADDED', 'N_FILE_UNREADABLE', 'N_FILE_TOO_BIG'],
  status: ['ST_ORIGINAL', 'ST_ORIGINAL_NOREF', 'ST_ORIGINAL_INELIGIBLE', 'ST_ORIGINAL_UNCHECKED', 'ST_ORIGINAL_PLAYER', 'ST_ORIGINAL_NOMATCH',
    'ST_ORIGINAL_OFF', 'ST_RESTORE_FAILED', 'ST_CHECKING', 'ST_IN_TIME', 'ST_CORRECTED', 'ST_CORRECTED_RATE',
    'ST_COMMUNITY', 'ST_HAND', 'ST_HAND_ORIGINAL', 'ST_HAND_RATIO', 'ST_HAND_ON_AUTO', 'ST_FIXED', 'ST_FIXED_HINT'],
  row: ['R_BACK_AUTO', 'R_REMOVE_HAND', 'R_USE_ORIGINAL', 'R_LINE', 'R_TAP', 'R_RATIO', 'R_RATIO_OFF', 'R_ADD_FILE'],
  stepLabel: ['R_STEP_EARLIER_COARSE', 'R_STEP_LATER_COARSE', 'R_STEP_EARLIER_FINE', 'R_STEP_LATER_FINE'],
  info: ['I_OWN_FILES_TV'],
  badge: ['B_FITS'],
  header: ['H_TIMING'],
  tool: ['T_LINE_TITLE', 'T_LINE_PROMPT', 'T_LINE_PAUSE', 'T_LINE_SEARCH', 'T_LINE_SEARCH_CLEAR', 'T_LINE_NO_MATCH',
    'T_EAR_HEAR', 'T_EAR_SEE', 'T_EAR_PROMPT_TOUCH', 'T_EAR_PLAY', 'T_EAR_PROMPT_PAUSED', 'T_EAR_PROMPT_HEAR', 'T_EAR_PROMPT_SEE',
    'T_EAR_MARK', 'T_EAR_MARK_AGAIN', 'T_EAR_PROMPT_REMOTE', 'T_EAR_PROMPT_AGAIN', 'T_EAR_QUESTION',
    'T_EAR_SOUND', 'T_EAR_SUBTITLE'],
  setting: ['S_NAME', 'S_DESCRIPTION', 'S_WEB_EXTRA'],
};
const CAP_BY_ROLE = {
  notice: { text: 'NOTICE_MAX_CHARS' },
  status: { text: 'STATUS_MAX_CHARS' },
  info: { text: 'STATUS_MAX_CHARS' },
  row: { text: 'ROW_LABEL_MAX_CHARS', detail: 'ROW_DETAIL_MAX_CHARS' },
  stepLabel: { text: 'ROW_LABEL_MAX_CHARS' },
  badge: { text: 'ROW_DETAIL_MAX_CHARS' },
};
const PLACEHOLDER = /\{([a-z]+)\}/gu;
const fill = (text, values) => text.replace(PLACEHOLDER, (_, key) => {
  assert.ok(key in values, `no value for {${key}}`);
  return values[key];
});
const longestFill = () => contract.fill;

test('every viewer string is present by id with its role and placeholders', () => {
  const ids = Object.entries(REQUIRED_COPY).flatMap(([role, list]) => list.map(id => [id, role]));
  assert.deepEqual(Object.keys(copy).sort(), ids.map(([id]) => id).sort(), 'copy ids');
  for (const [id, role] of ids) {
    const entry = copy[id];
    assert.equal(entry.role, role, `${id} role`);
    assert.equal(typeof entry.text, 'string', `${id} text`);
    assert.ok(entry.text.length > 0 && entry.text === entry.text.trim(), `${id} trimmed`);
    const used = [...`${entry.text}${entry.detail ?? ''}`.matchAll(PLACEHOLDER)].map(match => match[1]);
    assert.deepEqual(used, entry.placeholders ?? [], `${id} placeholders`);
    for (const key of used) assert.ok(['d', 'label'].includes(key), `${id} {${key}}`);
  }
  for (const id of ['R_LINE', 'R_TAP', 'R_RATIO']) assert.equal(typeof copy[id].detail, 'string', `${id} detail`);
});

test('fill values are the longest delay and the longest ratio label', () => {
  const longest = Math.max(...ratios.map(ratio => chars(ratio.label)));
  assert.equal(chars(contract.fill.label), longest);
  assert.ok(ratios.some(ratio => ratio.label === contract.fill.label));
  assert.equal(contract.fill.d, formatTenths(C.HAND_MAX_ABS_S * 10));
  assert.equal(chars(formatTenths(-C.HAND_MAX_ABS_S * 10)), chars(contract.fill.d));
});

test('filled copy stays within the length caps', () => {
  for (const [id, entry] of Object.entries(copy)) {
    const caps = CAP_BY_ROLE[entry.role];
    if (!caps) continue;
    for (const [field, capName] of Object.entries(caps)) {
      if (entry[field] === undefined) continue;
      const filled = fill(entry[field], longestFill());
      assert.ok(chars(filled) <= C[capName], `${id}.${field} "${filled}" is ${chars(filled)} > ${capName}`);
    }
  }
});

test('no long dash anywhere in the contract files; the minus sign only in step labels', () => {
  for (const [path, text] of [[CONTRACT_PATH, contractText], [VECTORS_PATH, vectorsText], [SELF_PATH, read(SELF_PATH)]]) {
    assert.ok(!LONG_DASHES.test(text), `${path} contains a long dash`);
    assert.ok(!ESCAPED_LONG_DASHES.test(text), `${path} contains an escaped long dash`);
  }
  assert.equal(contract.dashRule.allowedMinusSign, MINUS_SIGN);
  assert.deepEqual(contract.dashRule.allowedOnlyInRoles, ['stepLabel']);
  const offenders = [];
  walkStrings(contract, (value, where) => {
    if (!value.includes(MINUS_SIGN)) return;
    const id = where[1];
    const isStepLabelText = where[0] === 'copy' && copy[id]?.role === 'stepLabel' && where[2] === 'text';
    if (!isStepLabelText && where.join('.') !== 'dashRule.allowedMinusSign') offenders.push(where.join('.'));
  });
  assert.deepEqual(offenders, [], 'minus sign outside step labels');
  walkStrings(vectors, (value, where) => assert.ok(!value.includes(MINUS_SIGN), `vectors ${where.join('.')}`));
  for (const id of REQUIRED_COPY.stepLabel) {
    const text = copy[id].text;
    assert.ok(id.includes('EARLIER') ? text.includes(MINUS_SIGN) : !text.includes(MINUS_SIGN), id);
    assert.ok(!text.includes('-'), `${id} uses the minus sign, not a hyphen`);
  }
});

function walkStrings(node, visit, where = []) {
  if (typeof node === 'string') visit(node, where);
  else if (Array.isArray(node)) node.forEach((item, index) => walkStrings(item, visit, [...where, String(index)]));
  else if (node && typeof node === 'object') {
    for (const [key, value] of Object.entries(node)) {
      visit(key, [...where, key]);
      walkStrings(value, visit, [...where, key]);
    }
  }
}

test('copy never names a build, flavor, engine or player library', () => {
  const banned = /\b(lib)?mpv\b|media3|exoplayer|avplayer|avkit|aether|ksplayer|ffmpeg|engine|flavou?r|sideload|\blite\b|\bfull\b|store build|play build/iu;
  for (const [id, entry] of Object.entries(copy)) {
    for (const text of [entry.text, entry.detail].filter(Boolean)) assert.ok(!banned.test(text), `${id}: ${text}`);
  }
  for (const ratio of ratios) assert.ok(!banned.test(ratio.label), ratio.id);
});

test('removed strings are named for their files and never reused as contract copy', () => {
  const texts = new Set(Object.values(copy).flatMap(entry => [entry.text, entry.detail].filter(Boolean)));
  const surfaces = new Set(Object.values(contract.surfaceFiles).flat());
  assert.ok(contract.removedStrings.length >= 8);
  for (const removed of contract.removedStrings) {
    assert.equal(typeof removed.text, 'string');
    assert.ok(!texts.has(removed.text), `removed string reused: ${removed.text}`);
    assert.ok(removed.absentFrom.length > 0 && removed.absentFrom.every(path => surfaces.has(path)), removed.text);
  }
  for (const kept of contract.keptStrings) {
    assert.ok(kept.presentIn.every(path => surfaces.has(path)), kept.text);
    assert.equal(typeof kept.context, 'string');
  }
  for (const path of [...surfaces, ...Object.values(contract.platformContractFiles)]) {
    assert.ok(!path.startsWith('/') && !path.includes('..'), `${path} is repository relative`);
  }
});

// ---- Setting, remote gate, persistence -------------------------------------------------------------

test('setting, remote gate and persistence agree with the constants and the copy', () => {
  const { setting, remoteGate, persistence } = contract;
  assert.equal(setting.default, C.AUTO_TIMING_DEFAULT);
  assert.ok(setting.nativeKey.startsWith('stremiox.tracks.'), 'sits beside its sibling track keys');
  assert.equal(setting.nativeType, 'bool');
  assert.equal(setting.nativeSynced, true);
  assert.equal(setting.webSynced, false);
  for (const id of [setting.nameId, setting.descriptionId, setting.webExtraId]) assert.equal(copy[id]?.role, 'setting', id);

  assert.equal(remoteGate.name, 'subtitleSync');
  const combos = remoteGate.precedence.map(row => `${row.settingOn}/${row.gateOn}`).sort();
  assert.deepEqual(combos, ['false/false', 'false/true', 'true/false', 'true/true']);
  for (const row of remoteGate.precedence) {
    assert.deepEqual(row.allows, {
      referenceAttempt: row.settingOn,
      communityShift: row.settingOn && row.gateOn,
      candidateCheck: row.settingOn,
      handTools: true,
      savedHandRestore: true,
    }, `setting ${row.settingOn}, gate ${row.gateOn}`);
  }

  assert.ok(persistence.nativeKeyPrefix.endsWith('.'));
  assert.equal(persistence.synced, false);
  assert.deepEqual(persistence.baseKinds, ['none', 'ratio', 'automatic']);
  assert.deepEqual(persistence.recordFields, ['handSeconds', 'baseKind', 'ratioId', 'baseShiftMs', 'folded', 'updated']);
  assert.deepEqual(Object.keys(persistence.subtitleKeyPrefixes), vectors.vocabulary.mountKinds);
  for (const [kind, prefix] of Object.entries(persistence.subtitleKeyPrefixes)) assert.equal(prefix, `${kind}:`);
  assert.ok(persistence.viewerFileIdentityHostSuffix === '.invalid');
});

// ---- Vectors: conventions and math oracles ---------------------------------------------------------

const toTenths = ms => Math.floor((ms + 50) / 100);
const tenthsOf = seconds => Math.round(seconds * 10);
function formatTenths(tenths) {
  const sign = tenths >= 0 ? '+' : '-';
  const size = Math.abs(tenths);
  return `${sign}${Math.floor(size / 10)}.${size % 10}`;
}
const handBoundTenths = () => C.HAND_MAX_ABS_S * 10;
const nearly = (actual, expected, label) =>
  assert.ok(Math.abs(actual - expected) <= vectors.conventions.secondsTolerance, `${label}: ${actual} != ${expected}`);

function lineAnchorHand(pausedAtMs, cueShownStartMs, currentHandSeconds) {
  const tenths = tenthsOf(currentHandSeconds) + toTenths(pausedAtMs - C.LINE_REACTION_MS - cueShownStartMs);
  return Math.abs(tenths) > handBoundTenths() ? { refused: 'N_TOO_FAR' } : { handSeconds: tenths / 10 };
}

function earHand(heardAtMs, seenAtMs, currentHandSeconds) {
  if (Math.abs(heardAtMs - seenAtMs) > C.TWO_TAP_MAX_GAP_S * 1000) return { refused: 'N_TAPS_APART' };
  const tenths = tenthsOf(currentHandSeconds) + toTenths(heardAtMs - seenAtMs);
  return Math.abs(tenths) > handBoundTenths() ? { refused: 'N_TOO_FAR' } : { handSeconds: tenths / 10 };
}

function ratioFromAnchors(first, second) {
  const videoGap = second.videoMs - first.videoMs;
  const cueGap = second.cueMs - first.cueMs;
  if (Math.abs(videoGap) < C.ANCHOR_MIN_GAP_S * 1000 || cueGap === 0 || Math.sign(videoGap) !== Math.sign(cueGap)) return null;
  const measured = (videoGap / cueGap - 1) * 1e6;
  let best = { id: null, distance: Math.abs(measured) };
  for (const ratio of ratios) {
    const distance = Math.abs(measured - ppmOf(ratio));
    if (distance < best.distance) best = { id: ratio.id, distance };
  }
  return best.id && best.distance <= C.RATIO_SNAP_PPM ? best.id : null;
}

function retimed(cues, ratioId) {
  const { numerator, denominator } = ratioById.get(ratioId);
  const out = [];
  for (const cue of cues) {
    if (cue.startMs < 0 || cue.endMs <= cue.startMs) return null;
    // One mapping for both edges, as the engine's own retime does, so cues that touch keep
    // touching; the guard only fires for a 1 ms cue that would otherwise collapse.
    const startMs = Math.floor(cue.startMs * numerator / denominator);
    const endMs = Math.max(Math.floor(cue.endMs * numerator / denominator), startMs + 1);
    if (endMs > C.CUE_TIMELINE_MAX_MS) return null;
    out.push({ startMs, endMs, text: cue.text });
  }
  return out;
}

function srtTimestamp(ms) {
  const pad = (value, width) => String(value).padStart(width, '0');
  return `${pad(Math.floor(ms / 3_600_000), 2)}:${pad(Math.floor(ms / 60_000) % 60, 2)}:` +
    `${pad(Math.floor(ms / 1000) % 60, 2)},${pad(ms % 1000, 3)}`;
}

function srt(cues) {
  if (cues.length === 0) return null;
  let out = '';
  for (const [index, cue] of cues.entries()) {
    if (cue.startMs < 0 || cue.endMs <= cue.startMs || cue.endMs > C.CUE_TIMELINE_MAX_MS) return null;
    out += `${index + 1}\n${srtTimestamp(cue.startMs)} --> ${srtTimestamp(cue.endMs)}\n${cue.text}\n\n`;
  }
  return out;
}

function observedCorrection(sent, returned, confidence) {
  if (sent.length === 0 || sent.length !== returned.length) return { foldable: false, confidence };
  const shifts = sent.map((cue, index) => returned[index].startMs - cue.startMs);
  const sorted = [...shifts].sort((a, b) => a - b);
  const shiftMs = sorted[Math.floor((sorted.length - 1) / 2)];
  const span = sent.at(-1).startMs - sent[0].startMs;
  const ratePpm = sent.length < 2 || span === 0 ? 0
    : Math.floor(((returned.at(-1).startMs - returned[0].startMs) - span) * 1e6 / span + 0.5);
  const spreadMs = Math.max(...shifts.map(shift => Math.abs(shift - shiftMs)));
  const foldable = Math.abs(ratePpm) < C.RATE_NEGLIGIBLE_PPM && spreadMs <= C.FOLD_MAX_SPREAD_MS;
  return { shiftMs, ratePpm, spreadMs, foldable, confidence };
}

function lineWindow(cues, aroundShownMs, handSeconds) {
  const handMs = tenthsOf(handSeconds) * 100;
  const shown = cues.map(cue => cue.startMs + handMs);
  const inside = shown.map((ms, index) => [ms, index]).filter(([ms]) => Math.abs(ms - aroundShownMs) <= C.LINE_WINDOW_S * 1000);
  const start = inside.length ? inside[0][1] : 0;
  const end = inside.length ? inside.at(-1)[1] + 1 : 0;
  let nearest = null;
  const target = aroundShownMs - C.LINE_REACTION_MS;
  shown.forEach((ms, index) => {
    if (nearest === null || Math.abs(ms - target) < Math.abs(shown[nearest] - target)) nearest = index;
  });
  return { start, end, nearest };
}

// The line search oracle (conventions.lineSearchKey and conventions.lineSearch), written from the conventions
// alone. Keys are compared by code unit, which for whole keys is the same as by code point.
const SEARCH_APOSTROPHES = /['‘’ʼ`´＇]/gu;
function lineSearchKey(text) {
  return text.replace(SEARCH_APOSTROPHES, '').toLowerCase().normalize('NFKD').replace(/\p{M}+/gu, '')
    .replace(/ς/gu, 'σ').replace(/[^\p{L}\p{N}]+/gu, ' ').trim();
}

function lineSearch(lines, query, selected) {
  const wanted = lineSearchKey(query);
  if (!wanted) return { matches: lines.map(line => line.index), focus: selected };
  const matches = lines.filter(line => lineSearchKey(line.text).includes(wanted)).map(line => line.index);
  if (selected === null) return { matches, focus: matches[0] ?? null };
  let focus = null;
  for (const index of matches) if (focus === null || Math.abs(index - selected) < Math.abs(focus - selected)) focus = index;
  return { matches, focus };
}

test('delay formatting, tool and anchor math match the oracle', () => {
  assert.equal(vectors.schema, 'vortx.subtitle-timing.vectors');
  assert.equal(vectors.version, 1);
  for (const vector of vectors.formatDelay) {
    assert.equal(toTenths(vector.ms), vector.tenths, vector.id);
    assert.equal(formatTenths(vector.tenths), vector.text, vector.id);
  }
  for (const vector of vectors.lineAnchorHand) {
    const actual = lineAnchorHand(vector.pausedAtMs, vector.cueShownStartMs, vector.currentHandSeconds);
    assertOutcome(actual, vector.expected, vector.id);
  }
  for (const vector of vectors.earHand) {
    const actual = earHand(vector.heardAtMs, vector.seenAtMs, vector.currentHandSeconds);
    assertOutcome(actual, vector.expected, vector.id);
  }
  for (const vector of vectors.ratio) assert.equal(ratioFromAnchors(vector.first, vector.second), vector.expected, vector.id);
});

function assertOutcome(actual, expected, id) {
  if ('refused' in expected) return assert.deepEqual(actual, expected, id);
  assert.ok('handSeconds' in actual, `${id}: refused ${actual.refused}`);
  nearly(actual.handSeconds, expected.handSeconds, id);
}

test('line and ear tool event sequences match the oracle', () => {
  for (const vector of vectors.lineTool) {
    let anchor = null;
    let waiting = false;
    let pausedByTool = false;
    let outcome = { noChange: true };
    for (const event of vector.events) {
      if (event.type === 'open') {
        waiting = event.playback === 'playing';
        anchor = waiting ? null : event.positionMs;
      } else if (event.type === 'pause' && waiting) {
        anchor = event.positionMs;
        waiting = false;
        pausedByTool = event.by === 'toolControl';
      } else if (event.type === 'play') {
        if (anchor === null) waiting = true;
      } else if (event.type === 'seek') {
        anchor = null;
        waiting = true;
        pausedByTool = false;
      } else if (event.type === 'pick' && anchor !== null) {
        const result = lineAnchorHand(anchor, event.cueShownStartMs, vector.initialHandSeconds);
        outcome = 'refused' in result ? result : { ...result, resumes: pausedByTool };
        break;
      }
    }
    if ('handSeconds' in vector.expected) {
      nearly(outcome.handSeconds, vector.expected.handSeconds, vector.id);
      assert.equal(outcome.resumes, vector.expected.resumes, `${vector.id} resumes`);
    } else {
      assert.deepEqual(outcome, vector.expected, vector.id);
    }
  }
  for (const vector of vectors.earTool) {
    const presses = [];
    let outcome = null;
    for (const event of vector.events) {
      if (outcome) break;
      if (event.type === 'seek' || event.type === 'pause') {
        if (presses.length > 0) outcome = { refused: 'N_TAPS_APART' };
      } else if (event.type === 'press') {
        assert.equal(event.control, vector.form === 'remote' ? 'mark' : event.control, vector.id);
        presses.push(event);
        if (vector.form === 'touch' && presses.length === 2) {
          const heard = presses.find(press => press.control === 'hear');
          const seen = presses.find(press => press.control === 'see');
          assert.ok(heard && seen, `${vector.id} touch presses`);
          outcome = earHand(heard.atMs, seen.atMs, vector.initialHandSeconds);
        }
      } else if (event.type === 'answer') {
        assert.equal(vector.form, 'remote', vector.id);
        assert.equal(presses.length, 2, vector.id);
        const [first, second] = presses.map(press => press.atMs);
        outcome = event.first === 'sound'
          ? earHand(first, second, vector.initialHandSeconds)
          : earHand(second, first, vector.initialHandSeconds);
      }
    }
    assertOutcome(outcome ?? {}, vector.expected, vector.id);
  }
});

test('cue retiming, SRT output, observed correction and line window match the oracle', () => {
  for (const vector of vectors.retime) assert.deepEqual(retimed(vector.cues, vector.ratio), vector.expected, vector.id);
  for (const vector of vectors.srt) assert.equal(srt(vector.cues), vector.expected, vector.id);
  for (const vector of vectors.observedCorrection) {
    assert.deepEqual(observedCorrection(vector.sent, vector.returned, vector.confidence), vector.expected, vector.id);
  }
  for (const vector of vectors.lineWindow) {
    assert.deepEqual(lineWindow(vector.cues, vector.aroundShownMs, vector.handSeconds), vector.expected, vector.id);
  }
});

test('line search vectors: keys ignore case, accents, apostrophes and punctuation; the focus stays near the line', () => {
  assert.ok(vectors.lineSearchKey.length >= 9 && vectors.lineSearch.length >= 12);
  for (const vector of vectors.lineSearchKey) assert.equal(lineSearchKey(vector.text), vector.key, vector.id);
  for (const vector of vectors.lineSearch) {
    assert.deepEqual(lineSearch(vector.lines, vector.query, vector.selected), vector.expected, vector.id);
    const listed = new Set(vector.lines.map(line => line.index));
    assert.ok(vector.expected.matches.every(index => listed.has(index)), `${vector.id} lists only listed lines`);
    assert.ok(vector.expected.focus === null || vector.expected.matches.includes(vector.expected.focus) ||
      !lineSearchKey(vector.query), `${vector.id} focuses a listed match`);
  }
  for (const vector of vectors.lineSearch) {
    for (const line of vector.lines) assert.ok(!LONG_DASHES.test(line.text), `${vector.id} line text has no long dash`);
  }
});

// ---- Mount ledger ----------------------------------------------------------------------------------

test('mount ledger vectors: reselect never counts, a full ledger keeps the active subtitle', () => {
  for (const vector of vectors.mountLedger) {
    const entries = new Map();
    let bytes = 0;
    let active = null;
    for (const [index, op] of vector.ops.entries()) {
      const where = `${vector.id} op ${index}`;
      const key = `${op.subtitleKey}|${op.base}`;
      if (op.op === 'request') {
        let decision;
        if (entries.has(key)) {
          decision = { decision: 'reselect', trackId: entries.get(key) };
          active = { subtitleKey: op.subtitleKey, base: op.base };
        } else if (entries.size >= vector.maxFiles || bytes + op.bytes > vector.maxBytes) {
          decision = { decision: 'full' };
        } else {
          decision = { decision: 'add' };
        }
        assert.deepEqual(decision, op.expect, where);
      } else if (op.op === 'record') {
        assert.ok(!entries.has(key), `${where} records a base twice`);
        entries.set(key, op.trackId);
        bytes += op.bytes;
        active = { subtitleKey: op.subtitleKey, base: op.base };
      } else if (op.op === 'isVariant') {
        assert.equal([...entries.values()].includes(op.trackId), op.expect, where);
      } else if (op.op === 'active') {
        assert.deepEqual(active, op.expect, where);
      } else {
        assert.fail(`${where}: unknown op ${op.op}`);
      }
      if (op.base !== undefined) assertBase(op.base, where);
    }
  }
  const limits = vectors.mountLedger.map(vector => `${vector.platform}:${vector.maxFiles}`);
  assert.ok(limits.includes(`android:${C.ANDROID_MPV_RETAINED_FILES}`), 'Android libmpv limit vector');
  assert.ok(limits.includes('apple:128'), 'Apple libmpv limit vector');
});

function assertBase(base, where) {
  const ok = base === 'original' || base === 'engineCorrected' || (base.startsWith('ratio:') && ratioById.has(base.slice(6)));
  assert.ok(ok, `${where}: base ${base}`);
}

// ---- Timing page and state machine -----------------------------------------------------------------

const STEP_ROWS = ['R_STEP_EARLIER_COARSE', 'R_STEP_LATER_COARSE', 'R_STEP_EARLIER_FINE', 'R_STEP_LATER_FINE'];
const COMMUNITY_REASONS = new Set(['noReference', 'playerCannot', 'engineUnavailable']);
const VIEWER_EVENTS = new Set(['step', 'toolDelta', 'chooseRatio', 'useOriginal']);
const AUTOMATIC_EVENTS = new Set(['verdict', 'communityShift']);

function statusOf(state) {
  switch (state.kind) {
    case 'original':
      return {
        none: 'ST_ORIGINAL', noReference: 'ST_ORIGINAL_NOREF', notEligible: 'ST_ORIGINAL_INELIGIBLE',
        engineUnavailable: 'ST_ORIGINAL_UNCHECKED', playerCannot: 'ST_ORIGINAL_PLAYER',
        settingOff: 'ST_ORIGINAL_OFF', restoreFailed: 'ST_RESTORE_FAILED',
      }[state.reason];
    case 'checking': return 'ST_CHECKING';
    case 'noFit': return 'ST_ORIGINAL_NOMATCH';
    case 'correctedRate': return 'ST_CORRECTED_RATE';
    case 'corrected':
      if (state.source === 'community') return 'ST_COMMUNITY';
      return Math.abs(state.shiftMs) < C.NOTICE_MIN_SHIFT_MS ? 'ST_IN_TIME' : 'ST_CORRECTED';
    case 'hand':
      if (state.baseKind === 'ratio') return 'ST_HAND_RATIO';
      if (state.baseKind === 'automatic') return 'ST_HAND_ON_AUTO';
      return tenthsOf(state.handSeconds) === 0 ? 'ST_HAND_ORIGINAL' : 'ST_HAND';
    default: return undefined;
  }
}

function fillValuesFor(state) {
  if (state.kind === 'corrected') return { d: formatTenths(toTenths(state.shiftMs)) };
  if (state.kind === 'hand') {
    const values = { d: formatTenths(tenthsOf(state.handSeconds)) };
    if (state.baseKind === 'ratio') values.label = ratioById.get(state.ratioId).label;
    return values;
  }
  return {};
}

function pageOf({ state, settingOn, delayAvailable, externalActive }) {
  if (!delayAvailable && !externalActive) return { statusRows: ['ST_FIXED', 'ST_FIXED_HINT'], rows: [] };
  const rows = [];
  const handLike = state.kind === 'hand' || (state.kind === 'original' && state.reason === 'restoreFailed');
  if (handLike) rows.push(settingOn ? 'R_BACK_AUTO' : 'R_REMOVE_HAND');
  if (state.kind === 'corrected' || state.kind === 'correctedRate') rows.push('R_USE_ORIGINAL');
  if (delayAvailable) rows.push(...STEP_ROWS);
  if (externalActive && delayAvailable) rows.push('R_LINE');
  if (delayAvailable) rows.push('R_TAP');
  if (externalActive) rows.push('R_RATIO');
  return { statusRows: [statusOf(state)], rows };
}

test('timing page rows follow the state and the player', () => {
  for (const vector of vectors.timingPage) assert.deepEqual(pageOf(vector), vector.expected, vector.id);
});

function assertVocabulary(step, where) {
  const { vocabulary } = vectors;
  assert.ok(vocabulary.events.includes(step.event.type), `${where} event ${step.event.type}`);
  for (const effect of step.effects) {
    assert.ok(vocabulary.effects.includes(effect.effect), `${where} effect ${effect.effect}`);
    if (effect.base !== undefined) assertBase(effect.base, where);
  }
  assert.ok(vocabulary.states.includes(step.state.kind), `${where} state ${step.state.kind}`);
  if (step.state.kind === 'original') assert.ok(vocabulary.originalReasons.includes(step.state.reason), `${where} reason`);
  if (step.event.type === 'verdict') assert.ok(vocabulary.verdicts.includes(step.event.verdict), `${where} verdict`);
  if (step.event.type === 'mount') assert.ok(vocabulary.mountKinds.includes(step.event.kind), `${where} kind`);
  if (step.state.kind === 'hand') {
    assert.ok(Math.abs(tenthsOf(step.state.handSeconds)) <= handBoundTenths(), `${where} hand bound`);
    nearly(step.state.handSeconds, tenthsOf(step.state.handSeconds) / 10, `${where} hand on the grid`);
  }
}

const equalState = (a, b) => JSON.stringify(a) === JSON.stringify(b);

test('transition vectors: status lines and notices are the contract copy', () => {
  for (const vector of vectors.transitions) {
    for (const [index, step] of vector.steps.entries()) {
      const where = `${vector.id} step ${index}`;
      assertVocabulary(step, where);
      assert.equal(step.status, statusOf(step.state), `${where} status`);
      assert.equal(step.statusText, fill(copy[step.status].text, fillValuesFor(step.state)), `${where} status text`);
      const notices = step.effects.filter(effect => effect.effect === 'showNotice');
      assert.ok(notices.length <= 1, `${where} at most one notice`);
      for (const notice of notices) {
        assert.equal(copy[notice.id]?.role, 'notice', `${where} notice id`);
        const values = {};
        if (notice.d !== undefined) values.d = notice.d;
        if (notice.label !== undefined) values.label = notice.label;
        assert.equal(notice.text, fill(copy[notice.id].text, values), `${where} notice text`);
      }
    }
  }
});

test('transition vectors keep the protection rules and the attempt fences', () => {
  for (const vector of vectors.transitions) {
    const { context } = vector;
    let state = { kind: 'original', reason: 'none' };
    let mountKind = null;
    let liveAttempt = null;
    let communityApplied = false;
    for (const [index, step] of vector.steps.entries()) {
      const where = `${vector.id} step ${index}`;
      const { event, effects } = step;
      const names = effects.map(effect => effect.effect);
      if (event.type === 'load') communityApplied = false;
      if (event.type === 'mount') {
        mountKind = event.kind;
        assert.equal(names[0], 'cancelAttempt', `${where} a mount cancels first`);
        if (step.state.kind !== 'hand') {
          const reset = names.indexOf('resetDelay');
          assert.ok(reset >= 0, `${where} H6 resetDelay before a non-hand mount`);
          for (const later of ['mountRaw', 'mountPrepared', 'startAttempt']) {
            const at = names.indexOf(later);
            if (at >= 0) assert.ok(reset < at, `${where} H6 resetDelay before ${later}`);
          }
        }
      }
      // H5 and H6: every attempt starts on a zero delay written in the same step.
      const start = names.indexOf('startAttempt');
      if (start >= 0) {
        const reset = names.indexOf('resetDelay');
        assert.ok(reset >= 0 && reset < start, `${where} resetDelay before startAttempt`);
      }
      // H1: no automatic step changes what a viewer set by hand.
      const handLike = state.kind === 'hand' || (state.kind === 'original' && state.reason === 'restoreFailed');
      if (handLike && AUTOMATIC_EVENTS.has(event.type)) {
        assert.deepEqual(effects, [], `${where} H1 no effects`);
        assert.ok(equalState(step.state, state), `${where} H1 state unchanged`);
      }
      // H2: only a viewer action saves or posts; folded, ratio, automatic and own-file values never post.
      if (!VIEWER_EVENTS.has(event.type)) {
        assert.ok(!names.includes('save') && !names.includes('postCommunity'), `${where} H2 automatic save or post`);
      }
      if (names.includes('postCommunity')) {
        assert.notEqual(event.type, 'chooseRatio', `${where} a frame rate choice never posts`);
        assert.ok(context.postsCommunity, `${where} this platform never posts`);
        assert.ok(mountKind !== 'file', `${where} an own file never posts`);
        assert.equal(step.state.kind, 'hand', `${where} posts only a hand value`);
        assert.equal(step.state.baseKind, 'none', `${where} posts only against the original file`);
        assert.equal(step.state.folded, false, `${where} never posts a folded value`);
      }
      for (const save of effects.filter(effect => effect.effect === 'save')) {
        assert.equal(step.state.kind, 'hand', `${where} saves only a hand state`);
        nearly(save.record.handSeconds, step.state.handSeconds, `${where} saved value`);
        assert.equal(save.record.baseKind, step.state.baseKind, `${where} saved base`);
        assert.equal(save.record.folded, step.state.folded, `${where} saved fold flag`);
        assert.equal(save.record.ratioId, step.state.ratioId, `${where} saved ratio`);
        assert.deepEqual(Object.keys(save.record), ['handSeconds', 'baseKind', 'ratioId', 'baseShiftMs', 'folded'],
          `${where} record fields (updated is a clock value and is left out of the vectors)`);
      }
      // Superseded verdicts end silently.
      if (event.type === 'verdict' && !(state.kind === 'checking' && event.attempt === liveAttempt)) {
        assert.deepEqual(effects, [], `${where} superseded verdict has no effects`);
        assert.ok(equalState(step.state, state), `${where} superseded verdict changes nothing`);
      }
      // Rule 3: a community shift shows only from the three original reasons, once per load.
      if (event.type === 'communityShift') {
        const allowed = state.kind === 'original' && COMMUNITY_REASONS.has(state.reason) &&
          context.settingOn && context.communityGate && !communityApplied;
        if (allowed) {
          assert.deepEqual(names, ['applyDelay', 'showNotice'], `${where} community applies`);
          assert.equal(step.state.source, 'community', `${where} community state`);
        } else {
          assert.deepEqual(effects, [], `${where} community ignored`);
          assert.ok(equalState(step.state, state), `${where} community leaves the state`);
        }
      }
      if (step.state.kind === 'corrected' && step.state.source === 'community' && !equalState(step.state, state)) {
        assert.ok(!communityApplied, `${where} community applied twice in one load`);
        assert.ok(context.settingOn && context.communityGate, `${where} community needs the setting and the gate`);
        communityApplied = true;
      }
      for (const effect of effects) {
        if (effect.effect === 'startAttempt') liveAttempt = effect.attempt;
        if (effect.effect === 'cancelAttempt') liveAttempt = null;
      }
      if (event.type === 'delayResetFailed') liveAttempt = null;
      state = step.state;
    }
  }
});

test('every required vector of the transition table is present', () => {
  const covered = new Set(vectors.transitions.flatMap(vector => vector.covers));
  const ids = vectors.transitions.map(vector => vector.id);
  assert.equal(new Set(ids).size, ids.length, 'unique transition ids');
  for (const tag of vectors.requiredCoverage) assert.ok(covered.has(tag), `missing coverage: ${tag}`);
  for (const tag of covered) assert.ok(vectors.requiredCoverage.includes(tag), `undeclared coverage tag: ${tag}`);
  for (const vector of vectors.transitions) {
    for (const key of ['settingOn', 'communityGate', 'playerCanCheck', 'delayAvailable', 'postsCommunity']) {
      assert.equal(typeof vector.context[key], 'boolean', `${vector.id} context ${key}`);
    }
  }
  const allIds = Object.entries(vectors).filter(([, value]) => Array.isArray(value) && value[0]?.id)
    .flatMap(([, list]) => list.map(item => item.id));
  assert.equal(new Set(allIds).size, allIds.length, 'every vector id is unique');
});

// ---- Platform contract files (task 0.2): every lane's copy of the contract ---------------------------
//
// The Apple, Android and web apps each keep the constants, the frame rate table, the viewer copy and the
// setting and saved-record keys in one contract file (and Android its copy in strings.xml). They are read
// here as text, so this runner needs no compiler and no imports from the apps, and a value that drifts
// on one app fails here even when that app's own tests are not run.

const PLATFORM = contract.platformContractFiles;
const SOURCE_KINDS = ['apple', 'android', 'web'];
const COPY_IDS = Object.keys(copy);
const DETAIL_IDS = COPY_IDS.filter(id => copy[id].detail !== undefined);
const TIMING_STRING = /<string name="subtitle_timing_([a-z0-9_]+)">([^]*?)<\/string>/gu;
// Android keeps the timing copy in strings.xml, and the line search copy in a resource file of its own.
const ANDROID_STRING_FILES = [PLATFORM.androidStrings, PLATFORM.androidStringsLineSearch];
/** The subtitle timing string elements of every Android resource file that holds them, as one text. */
const androidTimingStrings = () =>
  ANDROID_STRING_FILES.map(path => [...readPlatform(path).matchAll(TIMING_STRING)].map(match => match[0]).join('\n')).join('\n');

function readPlatform(path) {
  assert.ok(existsSync(new URL(`../../${path}`, import.meta.url)), `platform contract file missing: ${path}`);
  return read(path);
}

// One escape decoder for Swift, Kotlin and TypeScript string literals: only the escapes these files use.
function unescapeLiteral(raw) {
  return raw.replace(/\\(u\{([0-9a-fA-F]+)\}|u([0-9a-fA-F]{4})|[nt"'\\$])/gu, (_, all, braced, plain) => {
    if (braced || plain) return String.fromCodePoint(Number.parseInt(braced ?? plain, 16));
    return { n: '\n', t: '\t' }[all] ?? all;
  });
}

// What Android shows for a string resource: quoted spans keep their spaces, the rest collapses runs of
// white space; backslash escapes and XML entities are decoded. A bare apostrophe or double quote outside
// a quoted span does not compile, so it is reported instead of decoded.
function androidResourceText(raw, where) {
  const xml = raw.replace(/&(amp|lt|gt|quot|apos|#\d+|#x[0-9a-fA-F]+);/gu, (_, name) => {
    if (name.startsWith('#x')) return String.fromCodePoint(Number.parseInt(name.slice(2), 16));
    if (name.startsWith('#')) return String.fromCodePoint(Number.parseInt(name.slice(1), 10));
    return { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" }[name];
  });
  let out = '';
  let quoted = false;
  for (let index = 0; index < xml.length; index += 1) {
    const char = xml[index];
    if (char === '\\') {
      const next = xml[index + 1];
      out += { n: '\n', t: '\t' }[next] ?? next;
      index += 1;
    } else if (char === '"') {
      quoted = !quoted;
    } else if (!quoted && char === "'") {
      assert.fail(`${where}: unescaped apostrophe outside quotes does not compile`);
    } else if (!quoted && /\s/u.test(char)) {
      if (!out.endsWith(' ')) out += ' ';
    } else {
      out += char;
    }
  }
  assert.ok(!quoted, `${where}: unbalanced quote`);
  return out.trim();
}

function numberLiteral(raw, where) {
  const text = raw.trim();
  if (text === 'true' || text === 'false') return text === 'true';
  const number = Number(text.replace(/_/gu, '').replace(/[LlFf]$/u, ''));
  assert.ok(Number.isFinite(number), `${where}: ${text} is not a number`);
  return number;
}

const CONSTANT_DECLARATION = {
  apple: name => new RegExp(`^\\s*static let ${name}(?:: [A-Za-z0-9]+)? = ([^\\n/]+?)\\s*$`, 'gmu'),
  android: name => new RegExp(`^\\s*const val ${name}(?:: [A-Za-z0-9]+)? = ([^\\n/]+?)\\s*$`, 'gmu'),
  web: name => new RegExp(`^export const ${name}(?:: [A-Za-z0-9]+)? = ([^\\n/]+?);\\s*$`, 'gmu'),
};

test('every platform contract file carries every constant with the contract value', () => {
  for (const kind of SOURCE_KINDS) {
    const text = readPlatform(PLATFORM[kind]);
    for (const [name, value] of Object.entries(C)) {
      const found = [...text.matchAll(CONSTANT_DECLARATION[kind](name))];
      assert.equal(found.length, 1, `${PLATFORM[kind]} declares ${name} once`);
      assert.equal(numberLiteral(found[0][1], `${PLATFORM[kind]} ${name}`), value, `${PLATFORM[kind]} ${name}`);
    }
  }
});

function appleCopy(text) {
  const entries = new Map();
  const declaration = /Copy\(\s*"([A-Z][A-Z0-9_]*)",\s*\.(\w+),\s*"((?:[^"\\\n]|\\.)*)"(?:,\s*detail:\s*"((?:[^"\\\n]|\\.)*)")?\s*\)/gu;
  for (const [, id, role, raw, detail] of text.matchAll(declaration)) {
    assert.ok(!entries.has(id), `apple declares ${id} twice`);
    entries.set(id, { role, text: unescapeLiteral(raw), detail: detail === undefined ? undefined : unescapeLiteral(detail) });
  }
  return entries;
}

function androidCopy(text) {
  const entries = new Map();
  const declaration = /^\s*const val ((?:N|ST|R|I|B|H|T|S)_[A-Z0-9_]+) = "((?:[^"\\\n]|\\.)*)"\s*$/gmu;
  for (const [, name, raw] of text.matchAll(declaration)) {
    assert.ok(!entries.has(name), `android declares ${name} twice`);
    entries.set(name, unescapeLiteral(raw));
  }
  return entries;
}

function androidStrings(text) {
  const entries = new Map();
  for (const [, name, raw] of text.matchAll(TIMING_STRING)) {
    assert.ok(!entries.has(name), `strings.xml declares subtitle_timing_${name} twice`);
    entries.set(name, androidResourceText(raw, `strings.xml subtitle_timing_${name}`));
  }
  return entries;
}

function webObject(text, name) {
  const start = text.indexOf(`export const ${name} = Object.freeze({`);
  assert.ok(start >= 0, `web declares ${name}`);
  const end = text.indexOf('\n}', start);
  assert.ok(end > start, `web ${name} is closed`);
  const entries = new Map();
  const member = /^\s*([A-Za-z][A-Za-z0-9_]*): "((?:[^"\\\n]|\\.)*)",?\s*$/gmu;
  for (const [, key, raw] of text.slice(start, end).matchAll(member)) {
    assert.ok(!entries.has(key), `web ${name} declares ${key} twice`);
    entries.set(key, unescapeLiteral(raw));
  }
  return entries;
}

test('every platform carries the viewer copy word for word, by id, and no copy of its own', () => {
  const apple = appleCopy(readPlatform(PLATFORM.apple));
  assert.deepEqual([...apple.keys()].sort(), [...COPY_IDS].sort(), 'apple copy ids');
  for (const id of COPY_IDS) {
    assert.equal(apple.get(id).role, copy[id].role, `apple ${id} role`);
    assert.equal(apple.get(id).text, copy[id].text, `apple ${id}`);
    assert.equal(apple.get(id).detail, copy[id].detail, `apple ${id} detail`);
  }

  const android = androidCopy(readPlatform(PLATFORM.android));
  const androidNames = [...COPY_IDS, ...DETAIL_IDS.map(id => `${id}_DETAIL`)];
  assert.deepEqual([...android.keys()].sort(), androidNames.sort(), 'android copy constants');
  for (const id of COPY_IDS) assert.equal(android.get(id), copy[id].text, `android ${id}`);
  for (const id of DETAIL_IDS) assert.equal(android.get(`${id}_DETAIL`), copy[id].detail, `android ${id}_DETAIL`);

  const resources = androidStrings(androidTimingStrings());
  const resourceNames = androidNames.map(name => name.toLowerCase());
  assert.deepEqual([...resources.keys()].sort(), resourceNames.sort(), 'strings.xml subtitle_timing_ names');
  for (const id of COPY_IDS) assert.equal(resources.get(id.toLowerCase()), copy[id].text, `strings.xml ${id}`);
  for (const id of DETAIL_IDS) {
    assert.equal(resources.get(`${id.toLowerCase()}_detail`), copy[id].detail, `strings.xml ${id} detail`);
  }

  const webText = readPlatform(PLATFORM.web);
  const web = webObject(webText, 'TIMING_COPY');
  assert.deepEqual([...web.keys()].sort(), [...COPY_IDS].sort(), 'web copy ids');
  for (const id of COPY_IDS) assert.equal(web.get(id), copy[id].text, `web ${id}`);
  const webDetail = webObject(webText, 'TIMING_COPY_DETAIL');
  assert.deepEqual([...webDetail.keys()].sort(), [...DETAIL_IDS].sort(), 'web detail ids');
  for (const id of DETAIL_IDS) assert.equal(webDetail.get(id), copy[id].detail, `web ${id} detail`);
});

function switchCases(text, header, where) {
  const start = text.indexOf(header);
  assert.ok(start >= 0, `${where}: ${header}`);
  const end = text.indexOf('\n    }', start);
  assert.ok(end > start, `${where}: ${header} is closed`);
  return new Map([...text.slice(start, end).matchAll(/case \.(\w+): ("(?:[^"\\]|\\.)*"|\d+)/gu)]
    .map(([, id, value]) => [id, value.startsWith('"') ? unescapeLiteral(value.slice(1, -1)) : Number(value)]));
}

test('every platform lists the frame rate ratios in contract order with the same values and labels', () => {
  const expected = ratios.map(({ id, label, numerator, denominator }) => ({ id, label, numerator, denominator }));

  const appleText = readPlatform(PLATFORM.apple);
  const enumStart = appleText.indexOf('enum SubtitleFrameRatio');
  assert.ok(enumStart >= 0, 'apple declares SubtitleFrameRatio');
  const appleBody = appleText.slice(enumStart);
  const appleIds = [...appleBody.slice(0, appleBody.indexOf('var numerator')).matchAll(/^\s*case (\w+)\s*$/gmu)].map(match => match[1]);
  const numerators = switchCases(appleBody, 'var numerator: Int64 {', 'apple');
  const denominators = switchCases(appleBody, 'var denominator: Int64 {', 'apple');
  const labels = switchCases(appleBody, 'var label: String {', 'apple');
  assert.deepEqual(appleIds.map(id => ({ id, label: labels.get(id), numerator: numerators.get(id), denominator: denominators.get(id) })),
    expected, 'apple ratios');

  const androidText = readPlatform(PLATFORM.android);
  const androidEntry = /^\s*R\w+\("(\w+)", "([^"]*)", (\d+)L?, (\d+)L?\)[,;]\s*$/gmu;
  assert.deepEqual([...androidText.matchAll(androidEntry)]
    .map(([, id, label, numerator, denominator]) => ({ id, label, numerator: Number(numerator), denominator: Number(denominator) })),
  expected, 'android ratios');

  const webText = readPlatform(PLATFORM.web);
  const webEntry = /\{ id: "(\w+)", label: "([^"]*)", numerator: (\d+), denominator: (\d+) \}/gu;
  assert.deepEqual([...webText.matchAll(webEntry)]
    .map(([, id, label, numerator, denominator]) => ({ id, label, numerator: Number(numerator), denominator: Number(denominator) })),
  expected, 'web ratios');
});

test('every platform names the same setting, remote gate and saved-record keys', () => {
  const { setting, remoteGate, persistence } = contract;
  const prefixes = Object.values(persistence.subtitleKeyPrefixes);
  const literal = value => `"${value}"`;
  const expectations = {
    apple: [setting.nativeKey, remoteGate.name, persistence.nativeKeyPrefix, persistence.viewerFileIdentityHostSuffix, ...prefixes],
    android: [setting.nativeKey, remoteGate.name, persistence.nativeKeyPrefix, persistence.legacyKeys.android, ...prefixes],
    web: [setting.webField, persistence.webKey, ...prefixes],
  };
  for (const [kind, values] of Object.entries(expectations)) {
    const text = readPlatform(PLATFORM[kind]);
    for (const value of values) assert.ok(text.includes(literal(value)), `${PLATFORM[kind]} names ${value}`);
  }
});

const ESCAPED_LONG_DASH_FORMS = /\\u\{?0*201[2-5]\}?|&#(?:x0*201[2-5]|821[0-3]);/iu;
const MINUS_SIGN_FORMS = new RegExp(`${MINUS_SIGN}|\\\\u\\{?0*2212\\}?|&#(?:x0*2212|8722);`, 'iu');
const EARLIER_STEP_LINE = /R_STEP_EARLIER_(COARSE|FINE)|subtitle_timing_r_step_earlier_(coarse|fine)/u;

test('no long dash in any platform contract file; the minus sign only on the earlier step labels', () => {
  for (const kind of [...SOURCE_KINDS, 'androidStrings']) {
    // strings.xml is shared with the rest of the Android app; the rule covers its subtitle timing strings,
    // with those of the line search resource file.
    const text = kind === 'androidStrings' ? androidTimingStrings() : readPlatform(PLATFORM[kind]);
    assert.ok(!LONG_DASHES.test(text), `${PLATFORM[kind]} contains a long dash`);
    assert.ok(!ESCAPED_LONG_DASH_FORMS.test(text), `${PLATFORM[kind]} contains an escaped long dash`);
    const minusLines = text.split('\n').filter(line => MINUS_SIGN_FORMS.test(line));
    assert.equal(minusLines.length, 2, `${PLATFORM[kind]} uses the minus sign on the two earlier step labels`);
    for (const line of minusLines) assert.match(line, EARLIER_STEP_LINE, `${PLATFORM[kind]} minus sign outside a step label`);
  }
});

test('removed strings are gone from their files and the audio Sync rows are still there', () => {
  for (const removed of contract.removedStrings) {
    for (const path of removed.absentFrom) {
      assert.ok(!readPlatform(path).includes(removed.text), `${path} still contains "${removed.text}"`);
    }
  }
  const delay = readPlatform('app/Sources/Player/PlayerAudioDelayControl.swift');
  assert.match(delay, /if original is AetherEngineController \{ return String\(localized: "Requested audio delay"\)/);
  assert.match(delay, /return String\(localized: "Sync"\)/);
  for (const path of ['app/Sources/PlayerScreen.swift', 'app/SourcesTV/TVPlayerView.swift']) {
    const source = readPlatform(path);
    const start = source.indexOf('if let edit = PlayerAudioDelayControl(');
    assert.ok(start >= 0, path);
    const rows = source.slice(start, start + 1400);
    assert.match(rows, /Row\(label: edit\.title, isHeader: true\)/, path);
    for (const action of ['earlier', 'later', 'reset']) {
      assert.ok(rows.includes('adjustAudioDelay(edit, .' + action + ')'), path + ' lost ' + action);
    }
  }
  for (const kept of contract.keptStrings) {
    for (const path of kept.presentIn) {
      const text = readPlatform(path);
      const present = path.endsWith('.xml') ? text.includes(`>${kept.text}<`) : text.includes(`"${kept.text}"`);
      assert.ok(present, `${path} lost the ${kept.context} "${kept.text}"`);
    }
  }
});

// ---- CI wiring (task 0.2) ----------------------------------------------------------------------------
//
// Every runner of this wave runs in the Apple source-contract job and is listed in both of that
// workflow's path filters; the inputs those runners read are path triggers too. The Android main-source
// test classes of this wave run in CI with :app:testPlayDebugUnitTest. They run in a step of their own:
// the owner-history step pins an exact class roster in owner-history-hosted.init.gradle and fails on any
// other class, so they cannot join its filter.

const SOURCE_CONTRACTS_WORKFLOW = '.github/workflows/source-contracts.yml';
const ANDROID_WORKFLOW = '.github/workflows/android.yml';
const TIMING_RUNNERS = {
  'scripts/test-subtitle-timing-core.sh': 'bash scripts/test-subtitle-timing-core.sh',
  'scripts/test-subtitle-timing-engine-seam.sh': 'bash scripts/test-subtitle-timing-engine-seam.sh',
  'scripts/test-subtitle-timing-surface.sh': 'bash scripts/test-subtitle-timing-surface.sh',
  'scripts/test-subtitle-timing-purge.sh': 'bash scripts/test-subtitle-timing-purge.sh',
  'scripts/tests/test_subtitle_timing_twins.py': 'python3 scripts/tests/test_subtitle_timing_twins.py',
  [SELF_PATH]: `node --test ${SELF_PATH}`,
};
const TIMING_RUNNER_INPUTS = [
  CONTRACT_PATH, VECTORS_PATH, PLATFORM.android, PLATFORM.androidStrings,
  'android/app/src/main/kotlin/com/vortx/android/player/PlayerChrome.kt',
];
const ANDROID_TIMING_TEST_CLASSES = [
  'com.vortx.android.player.PlayerSubtitleTimingHostTest',
  'com.vortx.android.player.PlayerSubtitleTimingSeamTest',
  'com.vortx.android.player.SubtitleEarTimingBarContractTest',
  'com.vortx.android.player.SubtitleKeptLinesTest',
  'com.vortx.android.player.SubtitleTimingChromeContractTest',
  'com.vortx.android.player.SubtitleTimingPlayerCapabilityContractTest',
  'com.vortx.android.player.subtitles.SubtitleCandidateFallbackTest',
  'com.vortx.android.player.subtitles.SubtitleMountLedgerTest',
  'com.vortx.android.player.subtitles.SubtitleTimingContractTest',
  'com.vortx.android.player.subtitles.SubtitleTimingMachineTest',
  'com.vortx.android.player.subtitles.SubtitleTimingMathTest',
  'com.vortx.android.player.subtitles.SubtitleTimingMemoryTest',
  'com.vortx.android.player.subtitles.SubtitleTimingSettingTest',
  'com.vortx.android.player.subtitles.SubtitleTimingToolsTest',
  'com.vortx.android.player.subtitles.ViewerSubtitleFileTest',
];

function block(text, startMarker, endMarker, where) {
  const start = text.indexOf(startMarker);
  assert.ok(start >= 0, `${where}: ${JSON.stringify(startMarker)}`);
  const end = text.indexOf(endMarker, start + startMarker.length);
  assert.ok(end > start, `${where}: ${JSON.stringify(endMarker)} after ${JSON.stringify(startMarker)}`);
  return text.slice(start, end);
}

const listedPaths = text => [...text.matchAll(/^ {6}- "([^"]+)"$/gmu)].map(match => match[1]);
const occurrences = (text, needle) => text.split(needle).length - 1;

test('every subtitle timing runner is a path trigger twice and a guarded run step once', () => {
  const workflow = readPlatform(SOURCE_CONTRACTS_WORKFLOW);
  const pullRequest = listedPaths(block(workflow, '\n  pull_request:\n    paths:\n', '\n  push:\n', 'pull_request paths'));
  const push = listedPaths(block(workflow, '\n  push:\n    branches: [main]\n    paths:\n', '\n  workflow_dispatch:\n', 'push paths'));
  const applePolicies = block(workflow, '\n  apple-policies:\n', '\n  web:\n', 'apple-policies job');
  for (const [runner, command] of Object.entries(TIMING_RUNNERS)) {
    assert.ok(existsSync(new URL(`../../${runner}`, import.meta.url)), `${runner} exists`);
    assert.equal(pullRequest.filter(path => path === runner).length, 1, `${runner} pull_request path`);
    assert.equal(push.filter(path => path === runner).length, 1, `${runner} push path`);
    const step = `\n      - run: ${command}\n        if: \${{ !cancelled() && steps.apple_prerequisites.outcome == 'success' }}\n`;
    assert.equal(occurrences(applePolicies, step), 1, `${runner} guarded run step in apple-policies`);
    assert.equal(occurrences(workflow, runner), 3, `${runner} appears three times`);
  }
  for (const input of TIMING_RUNNER_INPUTS) {
    assert.equal(pullRequest.filter(path => path === input).length, 1, `${input} pull_request path`);
    assert.equal(push.filter(path => path === input).length, 1, `${input} push path`);
  }
  assert.deepEqual(pullRequest, push, 'both path filters list the same paths in the same order');
});

test('every new Android main-source timing test class runs in the Android unit test workflow', () => {
  const workflow = readPlatform(ANDROID_WORKFLOW);
  const steps = workflow.split(/\n(?= {6}- name: )/u);
  const unitSteps = steps.filter(step => step.includes('./gradlew :app:testPlayDebugUnitTest'));
  const timingSteps = unitSteps.filter(step => ANDROID_TIMING_TEST_CLASSES.some(name => step.includes(`--tests ${name} `)));
  assert.equal(timingSteps.length, 1, 'one Android unit test step runs the subtitle timing classes');
  const [timing] = timingSteps;
  assert.ok(!timing.includes('owner-history-hosted.init.gradle'), 'the owner-history roster gate would refuse these classes');
  assert.ok(timing.includes('working-directory: android'), 'runs from the Android project');
  for (const name of ANDROID_TIMING_TEST_CLASSES) {
    const path = `android/app/src/test/kotlin/${name.replace(/\./gu, '/')}.kt`;
    const source = readPlatform(path);
    assert.match(source, new RegExp(`^class ${name.split('.').at(-1)} \\{`, 'mu'), `${path} declares the class`);
    assert.ok(source.includes('@Test'), `${path} has tests`);
    assert.equal(occurrences(timing, `--tests ${name} `), 1, `${name} is in the filter once`);
    for (const other of unitSteps.filter(step => step !== timing)) {
      assert.ok(!other.includes(`--tests ${name} `), `${name} stays out of the other unit test steps`);
    }
  }
});
