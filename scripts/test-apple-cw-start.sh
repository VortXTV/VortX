#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="${CW_START_TEST_ROOT:-$PWD/app/build}"
mkdir -p "$root"
out="$(mktemp -d "$root/cw-start.XXXXXX")"
trap 'rm -rf "$out"' EXIT
{
    echo 'import Foundation'
    echo 'enum EpisodePlaybackIdentity {'
    sed -n '/^    struct EpisodeNumbers:/,/^    }$/p; /^    static func provenEpisodeNumbers(/,/^    }$/p; /^    static func isEpisodicContext(/,/^    }$/p' app/SourcesShared/CoreModels.swift
    echo '}'
    sed -n '/^struct DebridFile:/,/^    var isSample:/p; /^    var isSample:/,/^    }$/ { /^    var isSample:/!p; }' app/SourcesShared/DebridResolver.swift
    echo '}'
    sed -n '/^struct DebridEpisode:/,/^}$/p' app/SourcesShared/DebridResolver.swift
    echo 'enum DebridResolve {'
    sed -n '/^    private static func fileComponents(/,/^    }$/p; /^    static func episodeMatches(/,/^    }$/p' app/SourcesShared/DebridResolver.swift
    echo '}'
    echo 'enum WatchedRelease {'
    sed -n '/^    static func isSuccessor(/,/^    }$/p' app/SourcesShared/EpisodePreparationSelection.swift
    echo '}'
} > "$out/Identity.swift"
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -j 1 -module-cache-path "$root/cache" \
    "$out/Identity.swift" app/SourcesShared/{AppleCWSeasonRolloverPolicy,AppleCWStart}.swift \
    app/Tests/AppleCWStartTests.swift -o "$out/check"
"$out/check"
