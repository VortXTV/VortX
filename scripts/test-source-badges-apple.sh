#!/usr/bin/env bash
# The Apple implementation against the same offline examples as Android and web.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d "$PWD/app/build/source-badges.XXXXXX")
trap 'rm -rf "$dir"; rmdir app/build 2>/dev/null || true' EXIT
python3 - "$dir" <<'PY'
import sys
import json, pathlib
fixture=json.loads(pathlib.Path("test/fixtures/source-badges-v1.json").read_text())
source=pathlib.Path("app/SourcesShared/SourceBadgeGlyphs.swift")
assert source.is_file(), "Apple badge catalogue is missing"
copy=json.loads(source.read_text().split('#"""')[1].split('"""#')[0])
for key in ("shapes", "runStyles", "badges", "lookup"):
    assert copy[key]==fixture[key], f"Apple {key} differ from the shared fixture"
assert copy["languages"]==fixture["conventions"]["languageNames"]
assert copy["swatches"]==fixture["colour"]["swatches"]
source_model=pathlib.Path("app/SourcesShared/SourceListModel.swift").read_text()
assert "torbox?.retireSwarmCounts(hits)" in source_model.split("Publishers.CombineLatest(debridCache.$cachedHashes")[0]
backup=pathlib.Path("app/SourcesShared/SettingsBackup.swift").read_text()
assert "fileDomain(full, badgeOwnerPrefix: badgeOwnerPrefix)" in backup, "file export must include per-profile badge choices"
settings=pathlib.Path("app/SourcesiOS/iOSSettingsView.swift").read_text()
nag=pathlib.Path("app/SourcesiOS/MoveSeedingNagView.swift").read_text()
# Settings has one backup section. The launch prompt keeps its own file export.
assert "case .backup: return AnyView(styledSettingsSection(backupSection))" in settings
root=pathlib.Path("app/SourcesiOS/iOSRootView.swift").read_text()
sheet=root.split(".sheet(isPresented: $showSeedingNag,",1)[1].split(".sheet(",1)[0]
assert "}) { MoveSeedingNagView() }" in sheet and "case .nag: nag" in nag
assert "styledSettingsSection(seedingSection)" not in settings
for host,section,label in [(settings, "var backupSection: some View", 'Label("Create Backup"'),
                           (nag, "var nag: some View", 'Text("Export backup instead"')]:
    view=" ".join(host.split())
    action=view.split(section,1)[1].split(label,1)
    assert len(action)==2, f"missing export control in {section}"
    button=action[0].rsplit("Button {",1)
    document="backupDocument = try BackupDocument.settings()"
    assert view.count("backupDocument =")==1 and len(button)==2, section
    assert document+" showBackupExporter = true" in button[1], section
    assert button[1].count("} label: {")==1 and button[1].rstrip().endswith("} label: {"), section
    assert ".fileExporter(isPresented: $showBackupExporter, document: backupDocument," in view, section
assert "badgeImportViewer = profiles.sourceBadgeViewer" in settings
assert "badgeImportViewer?.prefixIfCurrent(profiles.sourceBadgeViewer)" in settings
assert "CredentialScopeRegistry.shared.isSameOwner" in settings
assert "SettingsBackup.withoutSourceBadges" in settings
assert "SettingsBackup.makeBackup(badgeOwnerPrefix: viewer?.prefix)" in settings
assert "SourceBadgeChoice.store(nil, profile: badgeKey)" in pathlib.Path("app/SourcesShared/Profiles.swift").read_text()
assert "profiles.removeDeletedSourceBadgeChoices()" in pathlib.Path("app/SourcesiOS/iOSSettingsView.swift").read_text()
assert "private func pruneTombstonedProfiles() {\n        removeDeletedSourceBadgeChoices()" in pathlib.Path("app/SourcesShared/Profiles.swift").read_text()
# A disconnected renderer or chooser can still pass the pure model tests.
def wired(paths):
    for source, markers in paths.items():
        text=pathlib.Path("app", source).read_text()
        for marker in markers:
            assert marker in text, f"{source} lost {marker}"
        if source.endswith("/DetailView.swift") or source.endswith("/iOSDetailView.swift"):
            assert "StreamRanking.displayedRowFacts(stream, debridCached: nil)" in text, "chooser must not infer swarm eligibility"
            assert "checkedSwarms: torboxSearch.currentSwarmCounts()" in text
            assert "rowFacts(stream, debridCached: debridCached, checkedSwarms: checkedSwarms)" in text
            assert ".admitted(showSwarm: enabled)" in text and "StreamRanking.spokenSourceText(" in text
            assert "facts.swarmDescription" in text
wired({
    "SourcesTV/DetailView.swift": [".modifier(SourceBadgeOpacity(enabled: enabled))", ".modifier(SourceBadgeOpacity(enabled: enabled, detail: true))", "SourceBadgeScope(rows: shownRows.count, playback: presenter.request != nil)"],
    "SourcesiOS/iOSDetailView.swift": [".modifier(SourceBadgeOpacity(enabled: enabled))", ".modifier(SourceBadgeOpacity(enabled: enabled, detail: true))", "SourceBadgeScope(rows: plan.shown, playback: isSuspended)", r".environment(\.sourceBadgeHighlighted, active)"],
    "SourcesTV/SettingsView.swift": ["SourceBadgeSettings()"],
    "Sources/PlayerScreen.swift": ["let badgeStyle = PlayerSourceBadges.Style()", "StreamRanking.displayedRowFacts(stream, debridCached: nil)",
        "sourceBadges: badges", "PlayerSourceCard(", "isSourceChoice: true", "row.sourceBadges?.spoken ?? row.label",
        "pickSource(stream, origin: SourceOrigin(id: group.id, addon: group.addon))",
        "private func pickSource(_ stream: CoreStream, origin: SourceOrigin?) {\n        if let url = playableURL(for: stream) {\n            movieFiles.cancel()\n            switchStream(to: stream, url: url, userInitiated: true, explicitPick: true,",
        "addon: origin?.addon ?? addonName(for: stream), engineAddonBaseOverride: origin?.engineBase"],
    "SourcesTV/TVPlayerView.swift": ["let badgeStyle = PlayerSourceBadges.Style()", "StreamRanking.displayedRowFacts(stream, debridCached: nil)",
        "sourceBadges: badges", "sourceBadges: sourceBadges", "PlayerSourceCard(", "isSourceChoice: true", "row.sourceBadges?.spoken ?? row.label",
        "resolveAndSwitchStream(row)"],
    "SourcesiOS/iOSSettingsView.swift": ["SourceBadgeSettings()"],
    "SourcesShared/SourceRowBadges.swift": ["SourceBadgeShape(drawing:", "Text(verbatim: badge.spoken)", "plate(short)", "highlighted: focused || highlighted"],
    "SourcesShared/SourceBadgeSettings.swift": ["if let badges, badges.showsDetails", "badges.line", "choice.shouldShow(rows: rows, kids: viewer.isKids",
        "picker: profiles.needsPicker", "playback || gate.playerActive", "pinChallenge != nil", "eligible(choice.wrappedValue) == offered",
        '.onExitCommand { answer("back") }', ".keyboardShortcut(.cancelAction)", "SourceBadgeBook.shared.swatches",
        "await Task.yield()", "visit == Self.currentVisit", "ContinueWatchingPreferences.selectionEpoch",
        "sample: preview?().map(SourceBadgeSample.init)", "SourceBadgePreview(sample: .partial",
        'if selected.style == "tinted"', "ColorPicker(", "choice.tints.removeAll()",
        "SourceBadgePackEditor(", "SourceBadgePack.read(", "sample = ", "applying(style.layout)",
        "StreamRanking.customBadgeFacts(stream)", "StreamRanking.releaseLabel(stream)", "sourceBadgeLayout,",
        "profiles.editableBadgeVisit", "SourceBadgePack.replace("],
    "SourcesShared/SourceBadgePackEditor.swift": ["SourceBadgePack.preview(", "SourceBadgeImport.load(", "SourceBadgePreview(",
        "SourceBadgeLayout.Preset.allCases", "layout.toggle(", "layout.move(", "ShareLink(", "SourceBadgeEditor(",
        "StreamRanking.customBadgeFacts(", "keyboardShortcut(.cancelAction)", ".onExitCommand"],
    "SourcesTV/TVSourceRowBadgeLine.swift": ["if let palette", "SourceBadgeLines(row: SourceBadgeRow(", "languageCodes: facts.languageCodes", "layout: layout"],
    "SourcesiOS/iOSSourceRowBadges.swift": ["if let palette", "SourceBadgeLines(row: SourceBadgeRow(", "languageCodes: facts.languageCodes", "layout: layout"]
})
# Keep the production serializer and all its filters. Only the secret key prefixes need stubs.
prefix=backup.split("    // MARK: App I/O")[0]
(pathlib.Path(sys.argv[1])/"Backup.swift").write_text(prefix + """}
enum Keychain {
    static let fallbackKeyPrefix = "kcfallback."
    static let invalidationKeyPrefix = "keychain.invalidation."
}
""")
print("Apple source badges: shared drawings, text runs, language names and swatches match")
PY
# The native JSON value type is self-contained. Keep engine linkage out of these fixtures.
{ echo 'import Foundation'; sed -n '/^indirect enum VortxJSON: /,/^}/p' app/SourcesShared/VortxResourceBridge.swift; } > "$dir/NativeJSON.swift"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 \
  app/SourcesShared/SourceBadgeGlyphs.swift app/SourcesShared/SourceBadgeRules.swift \
  app/SourcesShared/OwnerHistoryExactJSON.swift "$dir/NativeJSON.swift" app/SourcesShared/NativeBadgeRecord.swift \
  app/SourcesShared/SourceBadgeColours.swift "$dir/Backup.swift" app/Tests/SourceBadgeTests.swift -o "$dir/badges"
"$dir/badges"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 \
  app/SourcesShared/SourceBadgeGlyphs.swift app/SourcesShared/SourceBadgeRules.swift \
  app/SourcesShared/OwnerHistoryExactJSON.swift "$dir/NativeJSON.swift" app/SourcesShared/NativeBadgeRecord.swift \
  app/SourcesShared/NativeBadgeProjection.swift app/Tests/SourceBadgeProjectionTests.swift -o "$dir/badge-projection"
"$dir/badge-projection"

# Exercise only offline fixtures. The badge importer uses the public address guard.
echo 'enum AddonPairingProtocol { static let maxManifestURLBytes = 8192 }' > "$dir/Pairing.swift"
packs=(
    app/SourcesShared/SourceBadgeRules.swift app/SourcesShared/SourceBadgeGlyphs.swift
    app/SourcesShared/OwnerHistoryExactJSON.swift app/SourcesShared/SourceBadgePack.swift
    app/SourcesShared/SourceBadgeImport.swift app/SourcesShared/AddonURLGuard.swift "$dir/Pairing.swift"
)
for fixture in SourceBadgePackTests SourceBadgeImportTests; do
    xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 \
        "${packs[@]}" "$dir/Backup.swift" "app/Tests/$fixture.swift" -o "$dir/$fixture"
    "$dir/$fixture"
done

# Use the actual production chrome, motion and playback gate. Only the ranker
# and profile roster need stubs for this separate cross-SDK type check.
cat > "$dir/UIStubs.swift" <<'SWIFT'
import SwiftUI
struct BadgeHost: View {
    var body: some View {
        SourceBadgeSettings().modifier(SourceBadgeScope(rows: 2, playback: false) { nil })
    }
}
enum ContinueWatchingPreferences { static let selectionEpoch: UInt64 = 0 }
@MainActor final class VortXSyncManager: ObservableObject {
    static let shared = VortXSyncManager()
}
SWIFT
sed -n '/^struct SourceRowFacts: /,/^}/p' app/SourcesShared/StreamRanking.swift >> "$dir/UIStubs.swift"
cat >> "$dir/UIStubs.swift" <<'SWIFT'
struct CoreStream: Decodable {
    struct Hints: Decodable { let filename: String? }
    let name, description, mediaServerSelectionID: String?
    let behaviorHints: Hints?
}
enum StreamRanking {
    static func customBadgeFacts(_ stream: CoreStream) -> SourceRowFacts { fatalError() }
    static func releaseLabel(_ stream: CoreStream) -> String? { "Unavailable" }
    static func spokenSourceText(_ text: String) -> String { text }
    static func spokenFacts(_ facts: SourceRowFacts) -> String { facts.factsLine }
    static func spokenPill(_ pill: String) -> String { pill }
}
@MainActor final class NativeBadgeProjection: ObservableObject {
    static let shared = NativeBadgeProjection()
    var basis: Int? = nil
    func choose(_ value: SourceBadgeChoice, from previous: SourceBadgeChoice, viewer: SourceBadgeViewer, basis: Int?) {}
    func reconcile() {}
}
@MainActor final class ProfileStore: ObservableObject {
    struct Profile { let id: UUID; let isKids: Bool }
    struct PickerPresentation { let pinChallenge: Profile? }
    static let shared = ProfileStore()
    var active: Profile?
    var sourceBadgeViewer: SourceBadgeViewer?
    var needsPicker = false
    var pinChallenge: Profile?
    func pickerPresentation() -> PickerPresentation { PickerPresentation(pinChallenge: pinChallenge) }
}
SWIFT
check() {
    local sdk="$1" target="$2"
    shift 2
    /usr/bin/nice -n 15 xcrun --sdk "$sdk" swiftc "$@" -swift-version 6 -strict-concurrency=complete \
      -target "$target" -module-cache-path "$dir/mc" "$dir/UIStubs.swift" \
      app/SourcesShared/FlowLayout.swift app/SourcesShared/FullscreenPlaybackGate.swift app/SourcesShared/ThemeManager.swift \
      app/SourcesShared/VisualEffects.swift app/SourcesShared/ReducedMotion.swift app/Sources/Player/PerformanceMode.swift \
      app/SourcesShared/Theme.swift app/SourcesShared/GlassStyle.swift app/SourcesShared/ChipButtonStyle.swift \
      "${packs[@]}" app/SourcesShared/SourceBadgeColours.swift app/SourcesShared/QRCodeImage.swift \
      app/SourcesShared/SourceBadgePackEditor.swift \
      app/SourcesShared/SourcePresentationPolicy.swift \
      app/SourcesShared/AddonDisplayText.swift app/SourcesShared/AddonSourceDisplay.swift \
      app/SourcesShared/SourceRowBadges.swift app/SourcesShared/SourceBadgeSettings.swift
    echo "Apple source badge settings and chooser type-checked on $target"
}
check appletvos arm64-apple-tvos18.0 -typecheck
check iphoneos arm64-apple-ios16.0 -typecheck
check macosx arm64-apple-macos14.0 -typecheck
check macosx "$(uname -m)-apple-macos14.0" -parse-as-library app/Tests/MacSourceLayoutTests.swift -o "$dir/mac-rows"
"$dir/mac-rows"
