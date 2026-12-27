#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
fixture_dir=$(mktemp -d "$PWD/app/build/player-skip-chrome.XXXXXX")
node --input-type=module - "$fixture_dir" <<'NODE'
import assert from 'node:assert/strict';
import {readFileSync, writeFileSync} from 'node:fs';
const source = readFileSync('app/Sources/PlayerScreen.swift', 'utf8');
const glass = readFileSync('app/SourcesShared/GlassStyle.swift', 'utf8');
const start = source.indexOf('private enum PlayerSkipChromePolicy {');
assert(start >= 0, 'extract shipping policy');
let depth = 1, end = source.indexOf('{', start) + 1;
for (; depth && end < source.length; end++) {
  if (source[end] === '{') depth++;
  if (source[end] === '}') depth--;
}
assert.equal(depth, 0);
writeFileSync(`${process.argv[2]}/Policy.swift`, source.slice(start, end).replace('private enum', 'enum'));
assert(source.includes('PlayerSkipChromePolicy.showsPrompt(controlsVisible: controlsVisible,'));
assert(source.includes('value: geometry.size.height'), 'actual chrome measurement');
assert(/PlayerSkipChromePolicy\.bottomPadding\(\s*sharesChrome: skipSharesChrome,\s*chromeHeight: Double\(bottomChromeHeight\)\)/.test(source),
       'Skip uses the same measured bar height before and after pointer movement');
const pill = source.slice(source.indexOf('private func skipPill('));
const manual = pill.slice(0, pill.indexOf('.accessibilityLabel(segment.skipNowLabel)'));
const tv = readFileSync('app/SourcesTV/TVPlayerView.swift', 'utf8');
const tvPill = tv.slice(tv.indexOf('private func skipPill('));
const tvManual = tvPill.slice(0, tvPill.indexOf('.accessibilityLabel(segment.skipNowLabel)'));
for (const label of [manual, tvManual]) {
    assert.match(label, /\.padding\(\.horizontal, /, 'center the skip symbol and countdown together');
    assert.doesNotMatch(label, /\.padding\(\.(leading|trailing),/, 'Cancel owns its own spacing');
}
for (const player of [source, tv]) {
    const host = player === tv ? 'private var optionsPanel:' : 'private func selectionSheet(';
    const sheet = player.split(host)[1].split('\n    }')[0];
    assert.match(sheet, /\.vortxPlayerPanel\(in:/, 'every choice in the shared player sheet needs the dark face');
    const still = player.split("private var stillWatchingOverlay: some View {")[1].split("\n    }")[0];
    assert.match(still, /\.vortxPlayerPanel\(in:/);
    assert.match(still, /white\.opacity\(0\.94\)/);
}
const timing = readFileSync('app/SourcesShared/SubtitleTimingViews.swift', 'utf8');
const linePicker = timing.split('struct SubtitleLinePickerView: View {')[1].split('struct SubtitleEarTimingBar: View {')[0];
assert.doesNotMatch(linePicker, /textSecondary|textTertiary/);
assert.match(timing.split('struct SubtitleEarTimingBar: View {')[1], /\.vortxPlayerPanel\(in: Capsule/);
assert.match(tv.split('private func lineSearchHint(')[1].split('\n    }')[0], /white\.opacity\(0\.94\)/);
assert.match(glass, /static let playerPanelShade = 0\.60\b/);
assert.match(glass, /func vortxPlayerPanel[\s\S]*?faceTint: Color\.black\.opacity\(VortXGlass\.playerPanelShade\)/);
assert(/\.padding\(\.horizontal, 17\)[\s\S]*\.contentShape\(RoundedRectangle\(cornerRadius: Theme\.Radius\.control, style: \.continuous\)\)\s*\}\s*\.buttonStyle\(\.plain\)\s*$/.test(manual),
       'the whole padded Skip label must receive clicks without claiming Cancel or the video');
assert(source.includes('!loadFailed, !stillWatchingPrompt,'), 'modal suppresses elevated manual Skip');
assert(source.includes('(!skipSharesChrome || !skipEditActive)'), 'Mac editor suppresses competing Skip action');
assert(source.includes('let promptAvailable = !controlsVisible && !isLocked'),
       'revealing manual Skip must not activate an automatic countdown during scrubbing');
assert(/private var skipSharesChrome: Bool \{\n        #if os\(macOS\)\n(?:        \/\/[^\n]*\n)*        return true\n/.test(source),
       'Mac Skip shares the chrome as a fixed layout fact, so the open editor always suppresses it');
assert(source.includes('withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }\n' +
                       '                #if os(macOS)\n' +
                       '                MacPlayerPointer.hideWithChrome()\n'),
       'the auto-hide takes the pointer with it through the guarded owner');
assert(!source.includes('NSCursor.'), 'the player never hides the pointer without the window guard');
const pointer = readFileSync('app/Sources/Player/MacPlayerPointer.swift', 'utf8');
assert.equal(pointer.split('NSCursor.setHiddenUntilMouseMoves(true)').length - 1, 1, 'one guarded pointer hide');
assert(pointer.indexOf('guard MacPlayerPointerPolicy.hidesWithChrome(currentScene()) else { return }') >= 0 &&
       pointer.indexOf('guard MacPlayerPointerPolicy.hidesWithChrome(currentScene()) else { return }') <
       pointer.indexOf('NSCursor.setHiddenUntilMouseMoves(true)'), 'the policy decides before AppKit hides');
const plateStart = glass.indexOf('private struct VortXPlayerBottomBackplateModifier:');
const plateEnd = glass.indexOf('extension View {', plateStart);
assert(plateStart >= 0 && plateEnd > plateStart, 'bound the actual shared video backplate');
const plate = glass.slice(plateStart, plateEnd);
assert(source.includes('.vortxPlayerBottomBackplate()') &&
       plate.includes('shadow: .bar') && plate.includes('tone: .scrim'),
       'video chrome uses the actual shared video scrim role');
console.log('PASS shipping consumer wiring; automatic-skip controls gate retained');
NODE
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -parse-as-library -num-threads 1 "$fixture_dir/Policy.swift" app/Sources/Player/MacPlayerPointer.swift \
  app/Tests/PlayerSkipChromeTests.swift -o "$fixture_dir/checks"
"$fixture_dir/checks"
xcrun swiftc -frontend -parse app/Sources/PlayerScreen.swift
printf 'Retained player chrome checks: %s\n' "$fixture_dir"
