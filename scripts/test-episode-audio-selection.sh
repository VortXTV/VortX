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
        sed -E 's/^final class (DebridKeys|DebridPlaybackAvailability|CommunityStreamGateway) \{/final class \1: Sendable {/
            s/static var stub = StubPrefs\(\)/@TaskLocal static var stub = StubPrefs()/'
    sed -n '/^struct DebridFile: /,/^}$/p' "$src/DebridResolver.swift"
    echo 'enum DebridResolve {'
    sed -n '/^    private static func fileComponents(/,/^    }$/p; /^    static func episodeMatches(/,/^    }$/p' "$src/DebridResolver.swift"
    echo '}'
    echo 'enum AppleCWCard {'
    sed -n '/^    static func isMovieLabel(/,/^    }$/p; /^    static func permitsMediaLocation(/,/^    }$/p; /^    static func permitsMedia(/,/^    }$/p' "$src/AppleCWStart.swift"
    echo '}'
    echo 'extension EpisodeSourceReceipt {'
    sed -n '/^    struct DirectNext {/,/^    }$/p' "$src/EpisodeSourceCollection.swift"
    echo '}'
    echo 'extension SeriesSourceSticky {'
    sed -n '/^    enum WatchedClass:/,/^    }$/p; /^    struct Snapshot:/,/^    }$/p' "$src/SeriesSourceSticky.swift"
    echo '}'
    sed -n '/^enum BingeAudioContinuityPolicy /,/^}$/p; /^struct BingeAudioInventoryAdmission</,/^}$/p' "$src/SeriesSourceSticky.swift"
    sed '/^\/\/ MARK: - Episode source owner/,$d' "$src/EpisodePreparationSelection.swift"
    echo 'extension EpisodeSourceOwner {'
    sed -n '/^    func watchedRelease(_ choice:/,$p' "$src/EpisodePreparationSelection.swift"
} >"$out/Selection.swift"
nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
    -j 1 -num-threads 1 -whole-module-optimization -module-cache-path "$root/episode-audio-cache" \
    "$src"/{DetailMetaRecoveryPolicy,CatalogRowResolution,SubtitleReleaseFingerprint}.swift \
    "$src"/{UsenetStreamValidation,DiagnosticPlaybackIntegrityPolicy,ProfileAddonPreferences,InstalledDebridAccess}.swift \
    "$src"/{SourceIndexContract,SourceSettlementPolicy,RankingMemo,StreamRanking,UsenetReleaseMemory,SourceTitleMatch}.swift \
    "$src"/{NextEpisodePreparationWork,PreparedEpisodeRetentionPolicy,PreparedEpisodePickStore}.swift \
    app/Sources/Player/AudioLanguagePolicy.swift "$src/CoreModels.swift" "$out/Selection.swift" \
    app/Tests/EpisodeAudioSelectionTests.swift -o "$out/check"
"$out/check"
