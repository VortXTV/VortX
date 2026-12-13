#!/usr/bin/env bash
# Verified track facts (Apple): the shared fixture (test/fixtures/verified-track-facts-v1.json, also read by the
# Android unit test VerifiedTrackFactsTest.kt) against the real store and language policy, then the store itself on
# a defaults suite of its own. One strict Swift 6 host executable; no app build, device, player or network. The
# defaults suite is removed again when the script ends, along with the build directory when this run created it.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d "$PWD/app/build/verified-track-facts.XXXXXX")
cleanup() {
  rm -rf "$dir"
  rmdir app/build 2>/dev/null || true
  defaults delete verified-track-facts-tests >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/verified-track-facts-tests.plist"
}
trap cleanup EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"
/usr/bin/nice -n 15 xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -parse-as-library -j 1 -num-threads 1 -module-cache-path "$dir/mc" -module-name VerifiedTrackFactsHarness \
  app/SourcesShared/VerifiedTrackFacts.swift \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/Tests/VerifiedTrackFactsTests.swift \
  -o "$dir/verified-track-facts"
"$dir/verified-track-facts" "$PWD/test/fixtures/verified-track-facts-v1.json"
