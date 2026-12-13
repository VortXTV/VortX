#!/usr/bin/env node
// Source contract for the Apple player time chrome wiring (scripts/test-player-time-chrome.sh). Reads the
// players, Settings and SettingsBackup as text; no compiler, app, device or network.
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const failures = [];
const check = (condition, message) => { if (!condition) failures.push(message); };

function section(text, start, end, label = start) {
  const a = text.indexOf(start);
  const b = a < 0 ? -1 : text.indexOf(end, a + start.length);
  if (a < 0 || b < 0) { failures.push(`missing production marker: ${label}`); return ''; }
  return text.slice(a, b);
}

// Apple TV: the label is a stop of its own, cycles on Select, follows the playback rate and redraws every second
// only while it shows a time of day; the clock sits on the bar; the bar stays while paused or while VoiceOver runs.
const tv = read('app/SourcesTV/TVPlayerView.swift');
check(/private enum Control: Hashable \{[^}]*\btimeLabel\b/.test(tv), 'TV: the time label is a Control the remote can select');
check(tv.includes('@AppStorage(PlayerTimeLabelCore.Keys.timeLabelMode)'), 'TV: the player reads the saved time label mode');
check(tv.includes('@AppStorage(PlayerTimeLabelCore.Keys.showClock)'), 'TV: the player reads the clock setting');
check(!tv.includes('endsAtClock'), 'TV: the fixed-rate Ends at line is gone');
const tvTimeline = section(tv, 'private var trickplayControls:', 'private func trickplayStatusBubble(');
check(/TVPlayerTimeLabel\([^)]*rate: playSpeed/.test(tvTimeline), 'TV: the label beside the bar gets the playback rate');
check(/TVPlayerTimeLabel\([^)]*focused: selected == \.timeLabel/.test(tvTimeline), 'TV: the label shows remote focus');
const tvLabel = section(tv, 'private struct TVPlayerTimeLabel: View', '\n}\n');
check(tvLabel.includes('PlayerTimeChrome.needsWallClockTick(') && tvLabel.includes('TimelineView(.periodic(from: .now, by: 1))'),
  'TV: the label redraws every second while it shows Ends at');
check(tvLabel.includes('PlayerTimeChrome.deviceLabel('), 'TV: the label text comes from the shared helper');
const tvClock = section(tv, 'private struct TVPlayerClock: View', '\n}\n');
check(tvClock.includes('TimelineView(.everyMinute)') && tvClock.includes('PlayerTimeChrome.deviceClock('), 'TV: the clock follows the minute');
const bar = section(tv, 'private var controlBar: some View', '/// Seekable ember bar');
check(/if showPlayerClock \{\s*TVPlayerClock\(\)/.test(bar), 'TV: the clock sits on the bar when Show clock is on');
const loop = section(tv, 'private func startHideLoop()', '// MARK: - "Still watching?" idle guard');
check(/PlayerBarAutoHide\.hides\([\s\S]*?paused: isPaused[\s\S]*?voiceOverRunning: PlayerAssistiveTechnology\.voiceOverRunning/s.test(loop),
  'TV: the hide loop keeps the bar while paused and while VoiceOver runs');
const vertical = section(tv, 'private func vertical(_ d: Int)', 'private func activate(');
check(vertical.includes('PlayerTVBarRow.vertical('), 'TV: Up and Down follow the shared row order');
const horizontal = section(tv, 'private func horizontal(_ d: Int)', '/// Up/down moves between');
check(horizontal.includes('case .timeLabel:') && horizontal.includes('PlayerTVBarRow.leftOfTimeLabel'), 'TV: Left from the label returns to the bar');
const activate = section(tv, 'private func activate(_ c: Control)', '/// Seed the skip editor');
check(/case \.timeLabel:[^\n]*PlayerTimeChrome\.cycleMode\(\)/.test(activate), 'TV: Select on the label moves to the next mode');
check(tv.includes('case .timeLabel: return "time-label"'), 'TV: VoiceOver has a time label target');
check(tv.includes('PlayerTimeLabelCore.copy["LABEL_HINT"]'), 'TV: VoiceOver says what selecting the label does');
check(tv.includes('id: "status.clock"'), 'TV: VoiceOver can read the clock');

if (failures.length) {
  for (const failure of failures) console.error('FAIL  ' + failure);
  process.exit(1);
}
console.log('PASS  player time chrome wiring');
