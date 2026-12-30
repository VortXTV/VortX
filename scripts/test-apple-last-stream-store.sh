#!/usr/bin/env bash
# The per-profile playback records on Apple devices, including the sealed link Continue Watching reopens.
# Real stores on this process's own defaults. No app, account, Keychain or network.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
out="$(mktemp -d "$PWD/app/build/last-stream.XXXXXX")"
name="last-stream-store-tests"
cleanup() {
    rm -rf "$out"
    rmdir app/build 2>/dev/null || true
    defaults delete "$name" >/dev/null 2>&1 || true
    rm -f "$HOME/Library/Preferences/$name.plist"
}
trap cleanup EXIT
xcrun swiftc -parse-as-library -j 2 \
    app/SourcesShared/{ReceiverURLPolicy,LastStreamStore,SavedLinkVault,SourcePin,SavedLinksStore}.swift \
    app/Tests/StoreDecodeQuarantineContractTests.swift -o "$out/$name"
"$out/$name"
# The device key must come from the Keychain and nowhere else.
grep -q 'Keychain.confirmedString(account)' app/SourcesShared/SavedLinkKey.swift
! grep -q 'UserDefaults\|print(\|DiagnosticsLog\|NSLog' app/SourcesShared/SavedLinkKey.swift
! grep -q 'print(\|DiagnosticsLog\|NSLog\|VXProbe' app/SourcesShared/SavedLinkVault.swift
echo "LAST_STREAM_STORE_GREEN"
