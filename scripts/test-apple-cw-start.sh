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
    sed -n '/^    struct EpisodeNumbers:/,/^    }$/p; /^    enum DeliveryQuery /,/^    }$/p; /^    static func provenEpisodeNumbers(/,/^    }$/p; /^    static func isEpisodicContext(/,/^    }$/p' app/SourcesShared/CoreModels.swift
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
python3 - <<'ROUTING'
from pathlib import Path
tv = Path("app/SourcesTV/HomeView.swift").read_text()
other = Path("app/SourcesiOS/iOSRootView.swift").read_text()
page = Path("app/SourcesShared/ContinueWatchingSourcePage.swift").read_text()
resolver = Path("app/SourcesShared/AppleCWSourceResolver.swift").read_text()
prepared = tv.split("private func startPreparedUpNext(", 1)[1].split("private func currentProfileLock", 1)[0]
assert "resolveResume(item)" in prepared and "openDetails(item)" not in prepared
assert tv.count("afterAutomaticLookup: true") == 1 and other.count("afterAutomaticLookup: true") == 2
assert page.index("accept(core.metaDetails)") < page.index("request.afterAutomaticLookup") < page.index("core.loadMeta(")
assert "attempt == 0" in page and ".onReceive(core.metaDetailsPublisher)" in page
assert resolver.index("saved?.immediateResume(") < resolver.index("cache.refreshForContinueWatching(")
assert "list.admittedEarlyWatchOrigin(" in resolver and "list.playbackReceiptIsCurrent(" in resolver
print("PASS stale prepared pick, immediate match, one automatic lookup with manual retry on both Apple hosts")
ROUTING
