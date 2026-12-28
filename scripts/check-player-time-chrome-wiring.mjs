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
check(/private enum Control: String, Hashable \{\s*case\b[^}]*\btimeLabel\b/.test(tv) &&
      tv.includes('case .select: activate(selected)'), 'TV: the time label is a Control the remote can select');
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
// The Apple TV main thread overflowed while instantiating the bar's type inside the scene.
// A computed 'some View' alone still nests that type and its temporaries in the parent.
check(/private struct TVPlayerLayer: View \{[\s\S]*?render: @MainActor \(\) -> AnyView/.test(tv) &&
      /TVPlayerLayer \{ controlBarContents \}/.test(bar) &&
      tv.includes('TVPlayerLayer { playerSceneWithLifecycle }'),
      'TV: control bar and lifecycle build in separate bodies with bounded parent types');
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
check(tv.includes('PlayerTimeChrome.text("LABEL_HINT")'), 'TV: VoiceOver says what selecting the label does');
check(tv.includes('id: "status.clock"'), 'TV: VoiceOver can read the clock');

// iPhone, iPad and Mac: the label observes the playback clock and cycles on a tap or a click; Ends at follows the
// rate; the clock sits under the top bar; press and hold plays faster with a pill and a tap of haptics; the
// iPad pointer can hold; the Mac scroll wheel seeks.
const phone = read('app/Sources/PlayerScreen.swift');
const controlLabels = section(tv, 'private func controlAccessibilityLabel(', 'private func remoteAccessibilityFocus(');
check(controlLabels.includes('PlayerTimeChrome.seek(-seekStepSeconds)') && controlLabels.includes('PlayerTimeChrome.seek(seekStepSeconds)'),
  'TV: VoiceOver announces the configured seek step in both directions');
check(controlLabels.includes('PlayerTimeChrome.control("Resume playback")') && controlLabels.includes('PlayerTimeChrome.control("Hide party chat")'),
  'TV: computed playback and chat controls use the current app language');
check(phone.includes('.accessibilityLabel(PlayerTimeChrome.seek(delta))') &&
      phone.includes('label: PlayerTimeChrome.seek(-(Double(seekStep) ?? 10))') &&
      phone.includes('label: PlayerTimeChrome.seek(Double(seekStep) ?? 10)'),
  'iOS and Mac: every seek button describes its actual step');
check(phone.includes('PlayerTimeChrome.control("Show player controls")') && phone.includes('PlayerTimeChrome.control("Enter Picture in Picture")'),
  'iOS and Mac: controls use the current app language');

check(!phone.includes('endsAtClock'), 'iOS and Mac: the fixed-rate Ends at line is gone');
const bottom = section(phone, 'private struct PlayerBottomTimeline:', 'private struct PlayerSkipEditorSection:');
check((bottom.match(/PlayerCyclingTimeLabel\(clock: clock, readout: readout\)/g) || []).length === 2,
  'iOS and Mac: both timeline layouts show the cycling label');
const leaf = section(phone, 'private struct PlayerCyclingTimeLabel: View', '\n}\n');
check(leaf.includes('@ObservedObject var clock: TimePosClock'), 'iOS and Mac: the label observes the playback clock');
check(leaf.includes('@AppStorage(PlayerTimeLabelCore.Keys.timeLabelMode)'), 'iOS and Mac: the label reads the saved mode');
check(leaf.includes('PlayerTimeChrome.needsWallClockTick(') && leaf.includes('TimelineView(.periodic(from: .now, by: 1))'),
  'iOS and Mac: the label redraws every second while it shows Ends at');
check(/PlayerTimeChrome\.deviceLabel\([^)]*rate: readout\.rate/.test(leaf), 'iOS and Mac: the label follows the playback rate');
// While the viewer scrubs, Time left and Ends at follow the knob, as on Apple TV (position: shown).
check(leaf.includes('@Binding private var scrubbing: Bool') && leaf.includes('@Binding private var scrubTarget: Double'),
  'iOS and Mac: the label observes the scrub itself, so a drag redraws only the label');
check(/PlayerTimeChrome\.deviceLabel\([^)]*position: scrubbing \? scrubTarget : clock\.position/.test(leaf),
  'iOS and Mac: the label counts from the knob while the viewer scrubs');
check(/TVPlayerTimeLabel\([^)]*position: shown/.test(tvTimeline) && tvTimeline.includes('let shown = scrubbing ? scrubTarget : currentTime'),
  'TV: the label counts from the knob while the viewer scrubs');
check(/Button \{[^}]*PlayerTimeChrome\.cycleMode\(\)/.test(leaf), 'iOS and Mac: a tap or a click moves to the next mode');
check(leaf.includes('.accessibilityHint(PlayerTimeChrome.text("LABEL_HINT"))'), 'iOS and Mac: VoiceOver says what the label does');
const factory = section(phone, 'private var bottomTimeline:', 'private var bottomSkipEditor:');
check(/PlayerTimeReadout\(duration: duration, rate: speed, segments:/.test(factory), 'iOS and Mac: the timeline gets the playback rate');
check(/PlayerTimeReadout\([\s\S]*?scrubbing: \$scrubbing, scrubTarget: \$scrubTarget/.test(factory),
  'iOS and Mac: the label gets the scrub state the knob uses');
check(phone.includes('@AppStorage(PlayerTimeLabelCore.Keys.showClock)'), 'iOS and Mac: the player reads the clock setting');
const controlsView = section(phone, '    private var controls: some View {', '    /// Cache selected-media labels');
check(/if showPlayerClock \{\s*PlayerClockReadout\(\)/.test(controlsView), 'iOS and Mac: the clock sits under the top bar when Show clock is on');
const clockLeaf = section(phone, 'private struct PlayerClockReadout: View', '\n}\n');
check(clockLeaf.includes('TimelineView(.everyMinute)') && clockLeaf.includes('PlayerTimeChrome.deviceClock('), 'iOS and Mac: the clock follows the minute');
check(phone.includes('@AppStorage(PlayerTimeLabelCore.Keys.holdSpeed)'), 'iOS and Mac: the player reads the hold speed');
const begin = section(phone, '    private func beginHoldSpeed() -> Bool {', '    private func endHoldSpeed() {');
check(begin.includes('PlayerHoldSpeed.begin(holdSpeedConditions, currentRate: speed, storedSpeed: storedHoldSpeed)'), 'iOS and Mac: the hold starts from the shared rule');
check(begin.includes('setPlaybackSpeed(hold.holdRate)') && begin.includes('Haptics.tap()'), 'iOS and Mac: the hold speeds up with a tap of haptics');
const end = section(phone, '    private func endHoldSpeed() {', '\n    }\n');
check(end.includes('hold.release(currentRate: speed)'), 'iOS and Mac: letting go returns to the speed from before');
check(/if let hold = holdSpeedPress \{\s*PlayerHoldSpeedPill\(hold: hold\)/.test(phone), 'iOS and Mac: a pill shows the hold speed');
const pill = section(phone, 'private struct PlayerHoldSpeedPill: View', '\n}\n');
check(pill.includes('.accessibilityLabel(hold.pill.accessibility)'), 'iOS and Mac: the pill reads as words');
const surface = section(phone, '@MainActor private struct PlayerVideoInteractionSurface: UIViewRepresentable', '#endif');
for (const contract of ['UILongPressGestureRecognizer', 'hold.minimumPressDuration = PlayerHoldSpeed.pressSeconds',
  'hold.allowableMovement = PlayerHoldSpeed.allowedMovement', 'UITouch.TouchType.indirectPointer',
  'guard let cycle = ownership.claimHold() else { return }', 'coordinator.hold?.isEnabled = holdEnabled && !locked',
  'coordinator.onHoldBegan = onHoldBegan', 'coordinator.onHoldEnded = onHoldEnded']) {
  check(surface.includes(contract), 'iPhone and iPad hold: ' + contract);
}
// A hold the player turned down gives its touch back, so letting go still toggles the controls.
check(/if onHoldBegan\(\) \{\s*holdCycle = cycle\s*\} else \{\s*ownership\.releaseHold\(cycle\)\s*\}/.test(surface),
  'iPhone and iPad: a turned-down hold is still a tap');
check(/PlayerVideoInteractionSurface\([^)]*holdEnabled: holdSpeedConditions\.allowsHold/s.test(phone), 'iPhone and iPad: the hold listens only where it can start');
const phoneSurfaceUse = section(phone, 'PlayerVideoInteractionSurface(locked:', '.modifier(PlayerKeyboardShortcuts');
check(phoneSurfaceUse.includes('onHoldBegan: { beginHoldSpeed() }') && phoneSurfaceUse.includes('onHoldEnded: { endHoldSpeed() }'),
  'iPhone and iPad: the surface hears whether the player took the hold');
const mac = section(phone, '@MainActor private struct MacPlayerPressSurface: View', '\n}\n');
check(mac.includes('PlayerPressTracker') && mac.includes('PlayerHoldSpeed.pressSeconds'), 'Mac: a long click holds after the same wait');
const wheel = section(phone, '@MainActor private struct MacPlayerWheelSeek: NSViewRepresentable', '\n}\n');
for (const contract of ['.scrollWheel', 'PlayerWheelSeek', 'hasPreciseScrollingDeltas', 'momentumPhase', 'NSScrollView']) {
  check(wheel.includes(contract), 'Mac scroll to seek: ' + contract);
}
check(/MacPlayerWheelSeek\(enabled: wheelSeekEnabled/.test(phone), 'Mac: the player listens for the scroll wheel');

// Settings: the same keys on every Apple settings screen. Apple TV has no press and hold tonight, so it has no
// hold speed row; iPhone, iPad and Mac have all three.
const tvSettings = read('app/SourcesTV/SettingsView.swift');
for (const key of ['timeLabelMode', 'showClock']) {
  check(tvSettings.includes(`@AppStorage(PlayerTimeLabelCore.Keys.${key})`), `Apple TV Settings: ${key} row`);
}
check(!tvSettings.includes('PlayerTimeLabelCore.Keys.holdSpeed'), 'Apple TV Settings: no hold speed row without a hold');
const phoneSettings = read('app/SourcesiOS/iOSSettingsView.swift');
check(phoneSettings.includes('PlayerTimeLabelCore.holdPill(speed, words: .device).text).tag(speed)'), 'iPhone, iPad and Mac Settings use the same hold label as the player');
for (const key of ['timeLabelMode', 'showClock', 'holdSpeed']) {
  check(phoneSettings.includes(`@AppStorage(PlayerTimeLabelCore.Keys.${key})`), `iPhone, iPad and Mac Settings: ${key} row`);
}
check(phoneSettings.includes('PlayerTimeLabelCore.holdSpeedChoices'), 'iPhone, iPad and Mac Settings: the hold speeds come from the shared list');
for (const word of ['"time label"', '"clock"', '"hold to speed up"']) {
  check(phoneSettings.includes(word), `iPhone, iPad and Mac Settings search finds ${word}`);
}

if (failures.length) {
  for (const failure of failures) console.error('FAIL  ' + failure);
  process.exit(1);
}
console.log('PASS  player time chrome wiring');
