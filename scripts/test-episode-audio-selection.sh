#!/usr/bin/env bash
# Run the prepared and cold selection paths offline with synthetic provider replies.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${EPISODE_AUDIO_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out="$(mktemp -d "$root/episode-audio.XXXXXX")"
trap 'rm -rf "$out"' EXIT
src=app/SourcesShared
{
    echo 'import Foundation'
    # The ranker shares the existing preference and transport doubles. None can start playback.
    sed -n '/^enum DebridService: /,/^\/\/ MARK: - Assertion harness/p' app/Tests/BingeSourceMemoryRaceContractTests.swift |
        sed -E '/^@MainActor enum LastStreamStore \{/,/^\}/d
            /^struct ResolvedPin:/d; /^enum SourcePinStore \{/,/^\}/d
            s/^final class (DebridKeys|DebridPlaybackAvailability|CommunityStreamGateway) \{/final class \1: Sendable {/
            s/static var stub = StubPrefs\(\)/@TaskLocal static var stub = StubPrefs()/
            s/static func activeIsKids\(\) -> Bool \{ false \}/nonisolated(unsafe) static var kids = false; static func activeIsKids() -> Bool { kids }/'
    sed -n '/^struct DebridFile: /,/^}$/p' "$src/DebridResolver.swift"
    echo 'enum DebridResolve {'
    sed -n '/^    private static func fileComponents(/,/^    }$/p; /^    static func episodeMatches(/,/^    }$/p' "$src/DebridResolver.swift"
    echo '}'
    echo 'enum WatchPartySourceMatch {'
    sed -n '/^    static func releaseName(/,/^    }$/p' "$src/WatchPartyWire.swift"
    echo '}'
    echo 'extension AppleCWCard {'
    sed -n '/^    static func meetsHistoryFloor(/,/^    }$/p; /^    static func acceptsMedia(/,/^    }$/p; /^    static func keepsPin(/,/^    }$/p' "$src/AppleCWSourceResolver.swift"
    sed -n '/^    static func listWait(/,/^    }$/p; /^    static func namesOnlyOtherLanguages(/,/^    }$/p' "$src/AppleCWSourceResolver.swift"
    echo '}'
    echo 'import CryptoKit'
    sed -n '/^struct CWPlayedRelease:/,/^}$/p' "$src/LastStreamStore.swift"
    echo '@MainActor enum LastStreamStore {'
    sed -n '/^    struct Entry: Codable, Equatable {/,/^    }$/p' "$src/LastStreamStore.swift"
    echo '}'
    sed -n '/^extension CWPlayedRelease {/,/^}$/p; /^extension LastStreamStore.Entry.SourceRow {/,/^}$/p; /^extension LastStreamStore.Entry {/,/^}$/p' "$src/AppleCWSourceResolver.swift"
    sed -n '/^struct CWInstalledSource: /,/^}$/p' "$src/AppleCWSourceResolver.swift"
    sed -n '/^struct StreamSource: /p' "$src/Addon.swift"
    sed -n '/^struct PlaybackMeta: /,/^}$/p' "$src/StremioAccount.swift"
    sed -n '/^struct EpisodeSourceProvider: /,/^}$/p; /^@MainActor final class EpisodeSourceReceipt {/,/^}$/p' "$src/EpisodeSourceCollection.swift"
    echo 'enum EpisodeSourceCollection { final class PanelReads {}'
    sed -n '/^    static func displayGroups(/,/^    }$/p' "$src/EpisodeSourceCollection.swift"
    echo '}'
    sed -n '/^struct SourcePin:/,/^}$/p; /^enum SourcePinScope:/p; /^struct ResolvedPin:/,/^}$/p; /^struct SourcePinContext:/,/^}$/p' "$src/SourcePin.swift"
    echo 'extension SourcePinStore {'
    sed -n '/^    nonisolated static func matches(/,/^    }$/p' "$src/SourcePin.swift"
    echo '}'
    echo 'extension SeriesSourceSticky {'
    sed -n '/^    enum WatchedClass:/,/^    }$/p; /^    struct Snapshot:/,/^    }$/p' "$src/SeriesSourceSticky.swift"
    echo '}'
    sed -n '/^enum BingeAudioContinuityPolicy /,/^}$/p; /^struct BingeAudioInventoryAdmission</,/^}$/p' "$src/SeriesSourceSticky.swift"
    sed '/^\/\/ MARK: - Episode source owner/,$d' "$src/EpisodePreparationSelection.swift"
    sed -n '/^extension WatchedRelease {/,/^}$/p; /^extension EpisodeSourceReceipt.DirectNext {/,/^}$/p' "$src/EpisodePreparationSelection.swift"
    sed -n '/^struct AppleManualEpisodeNavigationCandidate:/,/^}$/p' "$src/ManualEpisodeNavigationPolicy.swift"
    sed -n '/^struct WholeEpisodeRoute {/,$p' "$src/WholeEpisodeChoices.swift"
    echo 'extension EpisodeSourceReceipt {'
    sed -n '/^    func expectDirectNext(/,/^}$/p' "$src/EpisodePreparationSelection.swift"
    echo 'extension EpisodeSourceOwner {'
    sed -n '/^    func watchedRelease(_ choice:/,$p' "$src/EpisodePreparationSelection.swift"
    # The separate resolution suite checks the real cache witness. Inject its outcome for the decoder gate.
    echo 'struct DebridPlaybackRef { let service: DebridService; let hash: String }'
    echo 'struct DebridProviderSnapshot {}'
    echo 'enum EpisodeCacheWitness { static func hash(for row: CoreStream, url: URL, ref: DebridPlaybackRef?, providers: DebridProviderSnapshot?) -> String? { ref?.hash } }'
    sed -n '/^@MainActor extension EpisodeSourceOwner {/,/^}$/p' "$src/EpisodeAudioPlayback.swift"
} >"$out/Selection.swift"
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
    -j 1 -num-threads 1 -whole-module-optimization -module-cache-path "$root/episode-audio-cache" \
    "$src"/{AppleCWStart,AppleCWSourceChoice,DetailMetaRecoveryPolicy,CatalogRowResolution,SubtitleReleaseFingerprint}.swift \
    "$src"/{UsenetStreamValidation,DiagnosticPlaybackIntegrityPolicy,ProfileAddonPreferences,InstalledDebridAccess}.swift \
    "$src"/{SourceIndexContract,ReceiverURLPolicy,SourceSettlementPolicy,RankingMemo,StreamRanking,UsenetReleaseMemory,SourceTitleMatch}.swift \
    "$src"/{NextEpisodePreparationWork,PreparedEpisodeRetentionPolicy,PreparedEpisodePickStore,EpisodeResolutionBudget}.swift \
    app/Sources/Player/AudioLanguagePolicy.swift "$src/CoreModels.swift" "$out/Selection.swift" \
    app/Tests/EpisodeAudioSelectionTests.swift app/Tests/EpisodeContinuationTests.swift app/Tests/NamelessEpisodeTests.swift -o "$out/check"
"$out/check"
