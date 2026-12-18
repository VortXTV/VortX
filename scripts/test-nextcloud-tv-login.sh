#!/usr/bin/env bash
# Synthetic Login Flow v2 and DAV, using the production state machine under a network denial.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/nextcloud-tv.XXXXXX)
trap 'rm -rf "$dir"' EXIT
sed -n '/^enum CredentialMutationResult:/,/^}/p; /^enum CredentialDurableReadResult:/,/^}/p' \
  app/SourcesShared/CredentialScope.swift > "$dir/credential-results.swift"
xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
  "$dir/credential-results.swift" app/SourcesShared/Keychain.swift app/SourcesTV/NextcloudTVAccess.swift \
  app/SourcesShared/NetworkShares.swift app/SourcesTV/NextcloudTVSession.swift \
  app/SourcesTV/NextcloudTVWire.swift app/Tests/NextcloudTVLoginTests.swift -o "$dir/check"
/usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' "$dir/check"
python3 -I - <<'PY'
from pathlib import Path
tv = Path("app/SourcesTV")
route = (tv / "TVNetworkSharesView.swift").read_text()
view = (tv / "NextcloudTVView.swift").read_text()
wire = (tv / "NextcloudTVWire.swift").read_text()
code = view + wire + (tv / "NextcloudTVSession.swift").read_text()
assert "NextcloudTVViewer.capture()" in route and ".sheet(item: $nextcloud)" in route
assert "NetworkShareStore.shared.add(" in route and "TVAddNetworkShareView()" in route
for part in ("viewer.permitsCaptions", "capability.isCurrent()", "case .account(let account)",
             "sync.isSignedIn", "active.count == 1", "!user.isKids", ".onDisappear { session.retire()",
             "QRCodeImage.make(login)", "session.chooseFolder()", "session.browse(.choose",
             "owner.isCurrent ? owner : nil", "matches(ProfileStore.shared.profiles)", "!viewer.matches(roster)",
             "$pickedThisLaunch.dropFirst()", "$activeID.dropFirst()", "credentialScopeDidChangeNote",
             "owners.count == 1", "capability.facadeBinding.scope.ownerProfileID == profileID.uuidString",
             "admitted: { isLinkedOwner }", "owns: { isLinkedOwner }", "session.remember()",
             "session.reconnect()", "session.forget()", "session.revoke()", "role: .destructive"):
    assert part in view, part
assert "willPerformHTTPRedirection" in wire and "async -> URLRequest? { nil }" in wire
for forbidden in ("UserDefaults", "Keychain", "NetworkShareStore", "SettingsBackup", "PlaybackRequest",
                  "print(", "Logger(", "os_log(", "URLSession.shared", "URLSessionConfiguration.default"):
    assert forbidden not in code, forbidden
access = (tv / "NextcloudTVAccess.swift").read_text()
assert "Keychain.confirmedRead" in access and "Keychain.compareAndSetConfirmed" in access
for forbidden in ("UserDefaults", "SettingsBackup", "Keychain.set(", "Keychain.string(", "NetworkShareStore",
                  "print(", "Logger(", "os_log(", "URLSession", "appendingPathComponent"):
    assert forbidden not in access, forbidden
print("PASS TV caller, retention and credential boundaries")
PY
