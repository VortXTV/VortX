#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d app/build/addon-card-moves.XXXXXX)
trap 'rm -rf "$work"' EXIT
view=app/SourcesShared/AddonsView.swift
bridge=app/SourcesShared/CoreBridge.swift
facade=app/SourcesShared/VortxNativeCoreFacade.swift
# Compile the card's real capture and commit, with inert fixtures for the app stores.
{
  echo 'import Foundation'
  echo 'import CryptoKit'
  sed -n '/^@MainActor private struct AddonCardOrder {/,/^}$/p' "$view"
  sed -n '/^@MainActor private enum IPTVPlaylistAdmission {/,/^}$/p' app/SourcesShared/IPTVSettingsView.swift
  sed -n '/^enum AddonInstallOutcome:/,/^}$/p' app/SourcesShared/AddonPairingReducer.swift
  sed -n '/^func canonicalAddonIdentity(/,/^}$/p' app/SourcesShared/AddonPairingReducer.swift
  sed -n '/^@MainActor struct AddonManifestBatch {/,/^}$/p' app/SourcesShared/StremioImportView.swift
  sed -n '/^enum IPTVKind:/,/^}$/p; /^struct IPTVPlaylist:/,/^}$/p' app/SourcesShared/IPTVPlaylistStore.swift
  sed -n '/^indirect enum VortxJSON:/,/^}$/p' app/SourcesShared/VortxResourceBridge.swift
  echo 'enum VortxNativeProfiles {'
  for member in 'struct ExpectedAccountBinding:' 'static func expectedBinding(' 'private static func validUID(' \
                'private static func validateTransactionID(' 'private static func validateAccount('; do
    sed -n "/^    ${member}/,/^    }/p" app/SourcesShared/VortxNativeProfiles.swift
  done
  echo '}'
  echo 'enum VortxNativeWebsiteAddonEdits {'
  sed -n '/^    static func memberKey(/,/^    }/p' app/SourcesShared/VortxNativeWebsiteAddonEdits.swift
  echo '}'
  echo 'extension VortxNativeCoreFacade {'
  for member in 'var registryBinding:' 'func playlistInventoriesMatch(' 'func addonOrderIsCurrent(' 'func reorderAddonURLs(' 'private func addonOwner(' \
                'private func installedAddonURLs(' 'private func addonMemberKey(' 'private func addonDescriptor(' \
                'private func dispatchAddonMutation(' 'private struct AddonConfirmation {' 'func confirmsRemovedAddon('; do
    sed -n "/^    ${member}/,/^    }/p" "$facade"
  done
  echo '}'
  echo 'extension CoreBridge {'
  sed -n '/^    @MainActor func nativeAddonOrderGeneration(/,/^    }/p' "$bridge"
  sed -n '/^    struct NativeAddonEditTarget {/,/^    @MainActor @discardableResult/{ /^    @MainActor @discardableResult/!p; }' "$bridge"
  echo '@discardableResult'
  sed -n '/^    func reorderAddonsForActiveProfile(/,/^    }/p' "$bridge"
  echo '}'
  echo 'extension ProfileStore {'
  sed -n '/^    var activeSharesMainAddons:/p' app/SourcesShared/Profiles.swift
  sed -n '/^    @MainActor func setAddonOrder(/,/^    }/p' app/SourcesShared/Profiles.swift
  echo '}'
  cat app/Tests/AddonCardMoveTests.swift
} > "$work/Cards.swift"
grep -q '^@MainActor private struct AddonCardOrder {' "$work/Cards.swift" || {
  echo 'Missing installed-card order handling' >&2
  exit 1
}
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/AddonReorderMove.swift \
  app/SourcesShared/ProfileAddonPreferences.swift "$work/Cards.swift" -o "$work/cards"
"$work/cards"
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/IPTVConverterClient.swift \
  app/Tests/IPTVConverterClientTests.swift -o "$work/converter"
"$work/converter"
xcrun swiftc -frontend -parse "$view" "$bridge" "$facade" app/SourcesShared/Profiles.swift app/SourcesShared/IPTVSettingsView.swift \
  app/SourcesShared/StremioImportView.swift app/SourcesShared/NuvioImportView.swift
