#!/usr/bin/env bash
# Standalone synthetic player controls. Only external actions and the app environment are fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -n "${1:-}" ]]; then
    out=$1
    mkdir -p "$out"
else
    mkdir -p app/build
    out=$(mktemp -d "$PWD/app/build/player-actions.XXXXXX")
fi
python3 - "$out" <<'PY'
import pathlib, sys
out = pathlib.Path(sys.argv[1])
touch = pathlib.Path('app/Sources/PlayerScreen.swift').read_text()
tv = pathlib.Path('app/SourcesTV/TVPlayerView.swift').read_text()
def section(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]

assert 'PushLink("Customize player controls")' in pathlib.Path('app/SourcesiOS/iOSSettingsView.swift').read_text()
assert '"player controls"' in pathlib.Path('app/SourcesiOS/iOSSettingsView.swift').read_text()
assert 'NavigationLink { PlayerActionSettings() }' in pathlib.Path('app/SourcesTV/SettingsView.swift').read_text()
assert 'PlayerActionEditor(layout: $playerActionLayout)' in touch
assert 'ForEach(controls.leading' in tv and 'ForEach(controls.trailing' in tv
assert 'case .customizeControls: return actionEditorRows()' in tv
assert 'activateMenu(action)' in section(touch, '    private func touchRow(', '    private var desktopRow:')
fixture = pathlib.Path('app/Tests/PlayerActionChromeFixture.swift').read_text()
backup = pathlib.Path('app/SourcesShared/SettingsBackup.swift').read_text()
backup = section(backup, 'enum SettingsBackup {', '    /// 0.4 RENAME SEAM') + '}'
views = (section(touch, 'private struct PlayerControlButton:', 'private struct PlayerChapterInventoryOwner:')
         + section(touch, 'private struct PlayerTransportToolbar:', 'private struct PlayerLiveIndicator:')
         + section(touch, 'private struct PlayerTouchOptionAction:', 'private struct PlayerTouchOptionsPanel:'))
methods = (section(touch, '    private var bottomTransportToolbar:', '    #if !os(tvOS)')
           + section(touch, '    private func controlButton(', '    private func iconButton(')
           + section(touch, '    private var touchOptionsActions:', '    private var touchTransport:'))
tv_types = (section(tv, '    private enum Control:', '    @AppStorage(PlayerActionLayout.key)')
            + section(tv, '    private enum SkipField', '    /// Localize a display label'))
tv_methods = (section(tv, '    private struct ActionGroups', '    /// Left/right seeks on the scrubber')
              + section(tv, '    private func activate(_ c:', '    /// Seed the skip editor')
              + section(tv, '    @ViewBuilder private func actionButton(', '    /// Seekable ember bar')
              + section(tv, '    private var sleepControlRow:', '    private func engineRows()'))
fixture = (fixture.replace('// BACKUP_POLICY', backup)
           .replace('// TOUCH_VIEWS', views.replace('private ', ''))
           .replace('// TOUCH_METHODS', methods.replace('private ', ''))
           .replace('// TOUCH_TRANSPORT', section(touch, 'private struct PlayerTouchTransport:', '/// One provider refresh'))
           .replace('// TV_TYPES', tv_types).replace('// TV_METHODS', tv_methods))
(out / 'Chrome.swift').write_text(fixture)
PY
inputs=(
    app/SourcesShared/PlayerActionLayout.swift app/SourcesShared/PlayerActionEditor.swift
    app/SourcesTV/TVSettingsCategoryPolicy.swift "$out/Chrome.swift" app/Tests/PlayerActionLayoutTests.swift
)
flags=(-swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone -parse-as-library -j 1 -num-threads 1)
nice -n 15 xcrun swiftc "${flags[@]}" -target "$(uname -m)-apple-macos14.0" "${inputs[@]}" -o "$out/actions"
nice -n 15 "$out/actions"
for sdk in iphonesimulator appletvsimulator; do
    target=ios16.0
    if [[ "$sdk" == appletvsimulator ]]; then target=tvos18.0; fi
    nice -n 15 xcrun swiftc "${flags[@]}" -typecheck -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -target "$(uname -m)-apple-$target-simulator" "${inputs[@]}"
    echo "PASS $sdk production action views and routing typecheck"
done
