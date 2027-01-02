#!/usr/bin/env bash
# Exercise actual CW selection and ranking without an app, account or network.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${CW_SELECTION_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out="$(mktemp -d "$root/cw-selection.XXXXXX")"
trap 'rm -rf "$out"' EXIT
src=app/SourcesShared
{
    echo 'import Foundation'
    # Reuse the ranking collaborators. Provide isolated preferences and one available NZB backend.
    sed -n '/^enum DebridService: /,/^\/\/ MARK: - Assertion harness/p' app/Tests/BingeSourceMemoryRaceContractTests.swift |
        sed -E '/^@MainActor enum LastStreamStore \{/,/^\}/d
            /^struct ResolvedPin:/d; /^enum SourcePinStore \{/,/^\}/d
            s/^final class (DebridKeys|DebridPlaybackAvailability|CommunityStreamGateway) \{/final class \1: Sendable {/
            s/static var stub = StubPrefs\(\)/@TaskLocal static var stub = StubPrefs()/
            s/static func activeIsKids\(\) -> Bool \{ false \}/nonisolated(unsafe) static var kids = false; static func activeIsKids() -> Bool { kids }/
            /func canResolveUsenet\(/s/false/true/'
    sed -n '/^struct SourcePin:/,/^}$/p; /^enum SourcePinScope:/p; /^struct ResolvedPin:/,/^}$/p' "$src/SourcePin.swift"
    echo 'enum SourcePinStore {'
    sed -n '/^    nonisolated static func matches(/,/^    }$/p' "$src/SourcePin.swift"
    echo '}'
    sed -n '/^struct DebridFile: /,/^}$/p' "$src/DebridResolver.swift"
    echo 'enum DebridResolve {'
    sed -n '/^    private static func fileComponents(/,/^    }$/p; /^    static func episodeMatches(/,/^    }$/p' "$src/DebridResolver.swift"
    echo '}'
    sed '/^\/\/ MARK: - Episode source owner/,$d' "$src/EpisodePreparationSelection.swift"
    sed -n '/^struct StreamSource: /p' "$src/Addon.swift"
    sed -n '/^struct EpisodeSourceProvider: /,/^}$/p' "$src/EpisodeSourceCollection.swift"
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
    sed -n '/^struct AppleDirectSourceRefresh:/,/^}$/p' "$src/AppleDirectSourceRefresh.swift"
} > "$out/Selection.swift"
nice -n 15 swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -parse-as-library \
    -j 1 -num-threads 1 -whole-module-optimization -module-cache-path "$root/cw-selection-cache" \
    "$src"/{AppleCWStart,AppleCWSourceChoice,DetailMetaRecoveryPolicy,CatalogRowResolution,SubtitleReleaseFingerprint}.swift \
    "$src"/{UsenetStreamValidation,DiagnosticPlaybackIntegrityPolicy,ProfileAddonPreferences,InstalledDebridAccess}.swift \
    "$src"/{SourceIndexContract,ReceiverURLPolicy,SourceSettlementPolicy,RankingMemo,StreamRanking,UsenetReleaseMemory,SourceTitleMatch}.swift \
    "$src"/{NextEpisodePreparationWork,PreparedEpisodeRetentionPolicy,PreparedEpisodePickStore}.swift \
    app/Sources/Player/AudioLanguagePolicy.swift "$src/CoreModels.swift" "$out/Selection.swift" \
    app/Tests/AppleCWSourceChoiceTests.swift app/Tests/AppleCWSelectionTests.swift -o "$out/check"
"$out/check"
