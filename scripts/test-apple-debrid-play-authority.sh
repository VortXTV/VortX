#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/play-authority.XXXXXX)
source_file=app/SourcesShared/DebridResolver.swift
# Keep transport completely in memory: even an unexpected endpoint cannot escape the fixture.
{
  printf '%s\n' 'import Foundation' 'import CryptoKit' 'import Combine'
  sed -n '/^@MainActor$/,/^}$/p' app/SourcesShared/CloudSourceOrderControl.swift
  printf '%s\n' 'enum VortxNativeBootstrapArchive {'
  sed -n '/^    enum Failure: Error { case malformed, ambiguousCredentialCarrier/p; /^    private static func jsonUTF8View(/,/^    }/p; /^    private static func decodeJSON(/,/^    }/p; /^    static func requireUnambiguousJSON(/,/^    }/p; /^    private struct JSONMemberScanner {/,/^    }/p' app/SourcesShared/VortxNativeBootstrapArchive.swift
  printf '%s\n' '}'
  sed -n '/^actor DebridProviderTaskRegistry {/,/^}/p' app/SourcesShared/CredentialScope.swift
  printf '%s\n' 'extension CoreBridge {'
  sed -n '/^    @MainActor private func installedDebridGeneration(/,/^    }$/p; /^    @MainActor func restoredDebridID(/,/^    }$/p; /^    @MainActor .*func installedDebridChoice(/,/^    }$/p' app/SourcesShared/CoreBridge.swift
  printf '%s\n' '}'
  sed -n '/^extension LastStreamStore.Entry {/,/^}/p' app/SourcesShared/CoreModels.swift
  printf '%s\n' 'extension SourceListModel {'
  sed -n '/^    func libraryCheck(meta:/,/^    }/p' app/SourcesShared/SourceListModel.swift
  printf '%s\n' '}'
  for type in 'enum DebridCacheCheckResult' 'struct DebridProviderEvidence' 'struct DebridProviderSnapshot' 'enum DebridQuery' 'struct DebridFile' 'struct DebridEpisode' 'enum DebridError' \
              'struct DebridLibraryItem' 'enum DebridDate' 'protocol DebridResolving' 'extension DebridResolving' \
              'enum DebridSubmissionReceipt' 'enum DebridResolve' 'actor TorBoxResolver' 'extension TorBoxResolver' \
              'actor RealDebridResolver' 'extension RealDebridResolver' 'actor AllDebridResolver' 'extension AllDebridResolver' 'actor PremiumizeResolver' 'extension PremiumizeResolver' 'enum DebridForm' 'enum DebridHTTP' 'private extension Array'; do
    sed -n "/^$type[ :{]/,/^}/p" "$source_file"
  done | sed 's/session: URLSession/session: FixtureTransport/g'
  sed -n '/^\/\/ MARK: - Coordinator: cloud library aggregate/,$p' "$source_file"
  printf '%s\n' 'enum EpisodePlaybackIdentity {'
  for member in 'struct FileCandidate' 'struct EpisodeNumbers' 'enum DeliveryQuery' 'static func provenEpisodeNumbers' \
                'static func pickFileOffset' 'private static func normalizedFileIdentity' \
                'private static func episodeMatchScore' 'static func isEpisodicContext' 'static func providerArrayFallbackAllowed'; do
    sed -n "/^    $member[ (:]/,/^    }/p" app/SourcesShared/CoreModels.swift
  done
  printf '%s\n' '}' 'extension DebridCoordinator {'
  sed -n '/^    private func runProvider<Value: Sendable>(/,/^    }/p' "$source_file"
  sed -n '/^    func cacheCheck(permissions:/,/^    }/p' "$source_file"
  sed -n '/^    private func pick(_ service:/,/^    }/p' "$source_file"
  sed -n '/^    enum WatchResolution:/,/^    }/p' "$source_file"
  printf '%s\n' '    @MainActor'
  sed -n '/^    func resolveFirstPlayable(/,/^    }/p' "$source_file"
  sed -n '/^    func reresolve(service:/,/^    }/p' "$source_file"
  printf '%s\n' '}' '@MainActor'
  sed -n '/^enum CWResume {/,/^}/p' app/SourcesShared/CoreModels.swift
} > "$dir/production.swift"
# Exercise persisted provider choices without reading or changing the user's defaults.
sed 's/static let shared = InstalledDebridAccess()/static let shared = InstalledDebridAccess(read: { FixtureSettings.slots[$0] }, write: { FixtureSettings.slots[$0] = $1 })/' \
  app/SourcesShared/InstalledDebridAccess.swift > "$dir/access.swift"
grep -q 'FixtureSettings.slots' "$dir/access.swift"
xcrun swiftc -j 2 -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "$dir/production.swift" app/SourcesShared/ServiceHealthHistory.swift app/SourcesShared/CloudSourceOrder.swift "$dir/access.swift" app/Tests/DebridPlayAuthorityTests.swift -o "$dir/check"
printf 'Receipts: %s\n' "$dir"
"$dir/check" | tee "$dir/runtime.log"

# Drive the actual published cache across partial add-on replies and failed retries.
{
  printf '%s\n' 'import Foundation' 'import Combine' 'import CryptoKit' 'enum TorBoxUsenetResolver {'
  sed -n '/^    static func identifier(forNzbURL /,/^    }/p' "$source_file"
  printf '%s\n' '}'
  sed -n '/^struct DebridFile:/,/^}/p' "$source_file"
  printf '%s\n' '@MainActor'
  sed -n '/^final class DebridCacheAwareness:/,/^}/p' "$source_file"
} > "$dir/cache.swift"
xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "$dir/cache.swift" "$dir/access.swift" app/Tests/DebridCachePermissionTests.swift -o "$dir/cache"
"$dir/cache" | tee "$dir/cache.log"
