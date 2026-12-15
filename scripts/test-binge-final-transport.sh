#!/usr/bin/env bash
# The binge final transport on iOS, macOS and Apple TV: the one HTTP identity every next-episode warm shares
# with libmpv, the redirect capture of a bounded warm, when a captured final URL may be adopted at the advance
# and the one fallback to the add-on link.
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p app/build
test_dir=$(mktemp -d app/build/binge-final-transport.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/StreamRequestHeaderPolicy.swift \
  app/Sources/Player/PlayerMediaRequestIdentity.swift \
  app/Tests/PlayerMediaRequestIdentityTests.swift \
  -o "$test_dir/identity"
"$test_dir/identity"

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/StreamRequestHeaderPolicy.swift \
  app/SourcesShared/BoundedRangeWarmup.swift \
  app/SourcesShared/PreparedTransportPolicy.swift \
  app/Tests/PreparedTransportPolicyTests.swift \
  -o "$test_dir/policy"
"$test_dir/policy"

xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Tests/BingeFinalTransportWiringTests.swift \
  -o "$test_dir/wiring"
"$test_dir/wiring"
