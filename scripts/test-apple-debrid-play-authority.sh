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
  printf '%s\n' 'extension SourceListModel {'
  sed -n '/^    func libraryCheck(meta:/,/^    }/p' app/SourcesShared/SourceListModel.swift
  printf '%s\n' '}'
  for type in 'struct DebridProviderEvidence' 'struct DebridProviderSnapshot' 'enum DebridQuery' 'struct DebridFile' 'struct DebridEpisode' 'enum DebridError' \
              'struct DebridLibraryItem' 'enum DebridDate' 'protocol DebridResolving' 'extension DebridResolving' \
              'enum DebridSubmissionReceipt' 'enum DebridResolve' 'actor TorBoxResolver' 'extension TorBoxResolver' \
              'actor RealDebridResolver' 'actor AllDebridResolver' 'actor PremiumizeResolver' 'enum DebridForm' 'enum DebridHTTP' 'private extension Array'; do
    sed -n "/^$type[ :{]/,/^}/p" "$source_file"
  done | sed 's/session: URLSession/session: FixtureTransport/g'
  sed -n '/^\/\/ MARK: - Coordinator: cloud library aggregate/,$p' "$source_file"
  printf '%s\n' 'enum EpisodePlaybackIdentity {'
  for member in 'struct FileCandidate' 'struct EpisodeNumbers' 'static func provenEpisodeNumbers' \
                'static func pickFileOffset' 'private static func normalizedFileIdentity' \
                'private static func episodeMatchScore' 'static func isEpisodicContext' 'static func providerArrayFallbackAllowed'; do
    sed -n "/^    $member[ (:]/,/^    }/p" app/SourcesShared/CoreModels.swift
  done
  printf '%s\n' '}' 'extension DebridCoordinator {'
  sed -n '/^    private func pick(_ service:/,/^    }/p' "$source_file"
  sed -n '/^    enum WatchResolution:/,/^    }/p' "$source_file"
  printf '%s\n' '    @MainActor'
  sed -n '/^    func resolveFirstPlayable(/,/^    }/p' "$source_file"
  sed -n '/^    func reresolve(service:/,/^    }/p' "$source_file"
  printf '%s\n' '}' '@MainActor'
  sed -n '/^enum CWResume {/,/^}/p' app/SourcesShared/CoreModels.swift
} > "$dir/production.swift"
xcrun swiftc -j 2 -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "$dir/production.swift" app/SourcesShared/CloudSourceOrder.swift app/Tests/DebridPlayAuthorityTests.swift -o "$dir/check"
printf 'Receipts: %s\n' "$dir"
"$dir/check" | tee "$dir/runtime.log"
