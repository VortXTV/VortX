#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p app/build

source_file=app/SourcesShared/SyncSettingsView.swift
fixture_dir=$(mktemp -d "$PWD/app/build/move-seeding-status.XXXXXX")
trap 'rm -rf "$fixture_dir"' EXIT

# Compile the real production helper and mechanically extract the real syncNow method. The harness
# supplies only the manager state and action results that the extracted method reads or calls.
method_file="$fixture_dir/SyncNowMethod.swift"
sed -n '/^[[:space:]]*private func syncNow()/,/^[[:space:]]*private func submit()/p' "$source_file" \
    | sed '$d; s/private func syncNow()/func syncNow()/' > "$method_file"
test "$(grep -c 'func syncNow()' "$method_file")" -eq 1

# The move backup prompt's real backup action and the note it shows, extracted the same way.
nag_file=app/SourcesiOS/MoveSeedingNagView.swift
nag_members="$fixture_dir/NagMembers.swift"
sed -n '/^    private var setupNote: String?/,/^    \/\/ MARK: Not seeded yet/p' "$nag_file" \
    | sed '$d; s/^    private /    /' > "$nag_members"
test "$(grep -c 'var setupNote: String?' "$nag_members")" -eq 1
test "$(grep -c 'func backUpThisDevice() async' "$nag_members")" -eq 1

# The prompt's own view shows that note: in the signed-in branch, before its Back up / Try again button.
loading_view="$fixture_dir/AccountLoadingView.swift"
sed -n '/^    @ViewBuilder private var accountLoading: some View {/,/^    }$/p' "$nag_file" > "$loading_view"
note_shown=$(awk '
    /^        } else {$/ { branch = NR }
    /^            if let setupNote {$/ { note = NR }
    note && NR == note + 1 && /^                Text\(setupNote\)$/ { text = NR }
    /^            Button\(presentation == \.retry \|\| setupFailed \? "Try again" : "Back up now"\) {$/ { button = NR }
    END { print (branch && branch < note && text && text < button) ? "yes" : "no" }
' "$loading_view")
if [[ "$note_shown" != yes ]]; then
    echo 'FAIL: the move backup prompt shows its note above its backup button'
    exit 1
fi
echo 'PASS: the move backup prompt shows its note above its backup button'

harness_file="$fixture_dir/SyncNowHarness.swift"
{
    printf '%s\n' 'import Foundation'
    printf '%s\n' '@MainActor'
    printf '%s\n' 'final class SyncSettingsViewStatusHarness {'
    printf '%s\n' '    var sync = VortXSyncManager()'
    printf '%s\n' '    let authentication = AccountAuthenticationPresentation()'
    printf '%s\n' '    var syncing = false'
    printf '%s\n' '    var syncNote: String?'
    printf '%s\n' '    var showConflict = false'
    sed -n '1,240p' "$method_file"
    printf '%s\n' '}'
    printf '%s\n' '@MainActor'
    printf '%s\n' 'final class MoveSeedingNagHarness {'
    printf '%s\n' '    var sync = VortXSyncManager()'
    printf '%s\n' '    var savingBackup = false'
    printf '%s\n' '    var setupFailed = false'
    printf '%s\n' '    var setupPending = false'
    printf '%s\n' '    var dismissed = false'
    printf '%s\n' '    func dismiss() { dismissed = true }'
    cat "$nag_members"
    printf '%s\n' '}'
} > "$harness_file"

printf 'production source sha256: '
shasum -a 256 "$source_file" | awk '{print $1}'
printf 'extracted syncNow sha256: '
shasum -a 256 "$method_file" | awk '{print $1}'
printf 'move backup prompt sha256: '
shasum -a 256 "$nag_file" | awk '{print $1}'
printf 'status test sha256: '
shasum -a 256 app/Tests/MoveSeedingStatusTests.swift | awk '{print $1}'

xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    app/SourcesShared/MoveSeeding.swift \
    app/SourcesShared/AccountAuthenticationPresentation.swift \
    app/Tests/MoveSeedingStatusTests.swift \
    "$harness_file" \
    -o "$fixture_dir/move-seeding-status-tests"

"$fixture_dir/move-seeding-status-tests"

# Run the reminder policy separately from the status fixture. SettingsBackup uses
# just these two Keychain constants. Keep their production values without linking
# account sessions or accessing a user's real credential store.
{
    grep '^enum Keychain {' app/SourcesShared/Keychain.swift
    grep -E '^    static let (fallbackKeyPrefix|invalidationKeyPrefix) = ' app/SourcesShared/Keychain.swift
    echo '}'
} > "$fixture_dir/BackupKeys.swift"
# Compile the exact restore-time tracking gates without provider sessions.
{
    echo 'import Foundation'
    echo 'import os'
    sed -n '/^enum ExternalSyncToggle {$/,/^}$/p' app/SourcesShared/ExternalScrobbleProvider.swift
    sed -n '/^struct TrackerPermission: Equatable, Sendable {$/,/^}$/p' app/SourcesShared/ExternalSyncToggleSync.swift
} > "$fixture_dir/RestoreTracking.swift"
# The policy fixture writes a complete preferences domain. Give this process its own.
plutil -create xml1 "$fixture_dir/Info.plist"
plutil -insert CFBundleIdentifier -string "local.vortx.tests.reminder.$(uuidgen)" "$fixture_dir/Info.plist"
xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    app/SourcesShared/MoveSeeding.swift \
    app/SourcesShared/SettingsBackup.swift \
    app/SourcesShared/LegacySyncRetention.swift \
    app/Tests/MoveSeedingPolicyTests.swift \
    "$fixture_dir/BackupKeys.swift" "$fixture_dir/RestoreTracking.swift" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$fixture_dir/Info.plist" \
    -o "$fixture_dir/move-seeding-policy-tests"

"$fixture_dir/move-seeding-policy-tests"
