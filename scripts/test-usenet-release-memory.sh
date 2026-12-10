#!/usr/bin/env bash
# Usenet release memory (Apple): the fixed failure vocabulary, the release report an engine that advertises it
# returns with each create, the per-device memory with its lifetimes and provider-change clearing, and the
# ranker that sinks known-dead releases last and labels them. No app build, network, player, provider account
# or saved app data: the memory runs on its own defaults suite, removed again when the script ends, along with
# the build directory when this run created it empty.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
release_dir=$(mktemp -d "$PWD/app/build/usenet-release-memory.XXXXXX")
cleanup() {
  rm -rf "$release_dir"
  rmdir app/build 2>/dev/null || true
  defaults delete usenet-release-memory-tests >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/usenet-release-memory-tests.plist"
}
trap cleanup EXIT
host_arch="$(uname -m)"
case "$host_arch" in arm64|x86_64) ;; *) echo 'Unsupported host architecture' >&2; exit 2 ;; esac
host_sdk="$(xcrun --sdk macosx --show-sdk-path)"
swift_flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors
  -j 1 -num-threads 1 -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk"
  -module-cache-path "$release_dir/module-cache")

printf '%s\n' 'Usenet release memory, report and vocabulary'
# The routed resolver's actual memory rule, without the rest of the resolver (engine, Keychain, owner).
{
  printf '%s\n' 'import Foundation' 'enum UsenetLocalResolver {'
  sed -n '/^    static func rememberRelease(/,/^    }/p' app/SourcesShared/UsenetProvider.swift
  printf '%s\n' '}'
} > "$release_dir/resolver.swift"
grep -q 'memory.recordDead(nzbURLs: nzbURLs, postHash: hash)' "$release_dir/resolver.swift"
nice -n 15 xcrun swiftc "${swift_flags[@]}" \
  app/SourcesShared/NativeTransportPolicy.swift app/SourcesShared/UsenetNodeClient.swift \
  app/SourcesShared/UsenetReleaseMemory.swift app/SourcesShared/UsenetRoutingPolicy.swift \
  "$release_dir/resolver.swift" app/Tests/UsenetReleaseMemoryTests.swift -o "$release_dir/memory"
"$release_dir/memory"

printf '%s\n' 'Usenet release ranking (actual ranker and value types)'
node scripts/extract-ranking-cache-fixtures.cjs "$PWD" > "$release_dir/Fixtures.swift"
nice -n 15 xcrun swiftc "${swift_flags[@]}" -whole-module-optimization -module-name UsenetReleaseRanking \
  "$release_dir/Fixtures.swift" \
  app/SourcesShared/RankingMemo.swift app/SourcesShared/StreamRanking.swift \
  app/SourcesShared/SourceTitleMatch.swift app/SourcesShared/UsenetStreamValidation.swift \
  app/SourcesShared/SourceSettlementPolicy.swift app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/UsenetReleaseMemory.swift \
  app/Tests/UsenetReleaseRankingTests.swift -o "$release_dir/ranking"
"$release_dir/ranking"
