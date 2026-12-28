#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d app/build/addon-update-review.XXXXXX)
trap 'rm -rf "$work"' EXIT
view=app/SourcesShared/AddonsView.swift
store=app/SourcesShared/AddonStoreView.swift
bridge=app/SourcesShared/CoreBridge.swift
# Exercise the actual prompt, tap and installer with a local registry and in-memory responses.
{
    echo 'import Foundation'
    echo 'import SwiftUI'
    sed -n '/^func canonicalAddonIdentity(/,/^}$/p; /^func isAddonConfigurationPageURL(/,/^}$/p; /^enum AddonInstallOutcome:/,/^}$/p' app/SourcesShared/AddonPairingReducer.swift
    echo 'extension CoreBridge {'
    sed -n '/^    private func addonPairingIsCurrent(/,/^    }/p' "$bridge"
    sed -n '/^    struct NativeAddonEditTarget {/,/^    }/p; /^    @MainActor func nativeAddonEditTargetIsCurrent(/,/^    }/p' "$bridge"
    sed -n '/^    struct AddonUpdateReview {/,/^    \/\/\/ Legacy facade:/{ /^    \/\/\/ Legacy facade:/!p; }' "$bridge"
    sed -n '/^    func normalizedAddonURL(/,/^    }/p; /^    func installAddon(/,/^    }/p; /^    func installAddonConfirmed(/,/^    }/p' "$bridge"
    sed -n '/^    private static func hasNonEmptyIdentity(/,/^    }/p; /^    private static func looksLikeHTMLBody(/,/^    }/p' "$bridge"
    echo '}'
    echo 'extension AddonForm {'
    sed -n '/^    private func installField(/,/^    }/p; /^    private func clearInstall()/,/^    }/p' "$view"
    sed -n '/^    private func retireAddonViewer()/,/^    }/p' "$view"
    sed -n 's/^ *\.onReceive(.*VortXSyncManager\.credentialScopeDidChangeNote)) { _ in \(.*\) }$/    func accountChanged() { \1 }/p
            s/^ *\.onReceive(.*LegacyWatchOwnership\.sessionDidChange)) { _ in \(.*\) }$/    func sessionChanged() { \1 }/p
            s/^ *\.onReceive(profiles\.\$pickedThisLaunch\.dropFirst()) { picked in \(.*\) }$/    func picker(_ picked: Bool) { \1 }/p
            s/^ *\.onDisappear { \(clearInstall()\) }$/    func leave() { \1 }/p' "$view"
    sed -n '/^    private func install(_ editor:/,/^    }/p; /^    private func runInstall(/,/^    }/p' "$view"
    echo 'func dialog() -> some View { EmptyView()'
    sed -n '/^            \.confirmationDialog("Add-on already installed"/,/^            }$/p' "$view"
    echo '}'
    echo 'func prompt() -> () -> Void {'
    echo '    submitDraft()'
    echo '    let review = updateReview!'
    echo '    updateReview = nil'
    echo '    return { [self] in'
    sed -n 's/^ *Button("Update") { \(.*\) }$/        \1/p' "$view"
    echo '    }'
    echo '}'
    echo '}'
    echo 'extension AddonEditor {'
    sed -n '/^    private func update() {/,/^    }/p' "$view"
    echo '}'
    echo 'extension AddonStoreForm {'
    sed -n '/^    private func installStore(/,/^    }/p' "$store"
    echo '}'
    cat app/Tests/AddonUpdateReviewTests.swift
} > "$work/Review.swift"
grep -q 'presenting: updateReview) { review in' "$view"
grep -Fq 'return Button { if !isInstalled { installStore(addon) } }' "$store"
grep -Fq 'Button(isInstalling ? "Installing…" : "Install") { installStore(addon) }' "$store"
grep -q 'Button(installing .*install(editor, text: shown)' "$view"
xcrun swiftc -swift-version 6 -parse-as-library -warnings-as-errors "$work/Review.swift" -o "$work/review"
"$work/review"
check_addon_review_sdk() {
    local sdk
    sdk=$(xcrun --sdk "$1" --show-sdk-path)
    xcrun swiftc -swift-version 6 -parse-as-library -warnings-as-errors -sdk "$sdk" -target "$2" -typecheck "$work/Review.swift"
    echo "PASS $2 dialog and installer type check"
}
check_addon_review_sdk iphoneos arm64-apple-ios16.0
check_addon_review_sdk appletvos arm64-apple-tvos18.0
xcrun swiftc -frontend -parse "$view" "$bridge" "$store"
