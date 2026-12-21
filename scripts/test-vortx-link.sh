#!/usr/bin/env bash
# Links that open VortX: the Apple twin of the shared link parser and builder, replayed against the shared
# vectors file, and the iPhone, iPad and Mac link admission, then type checked on the tvOS, tvOS Lite, iOS and
# macOS SDKs. Also runs the Infuse round trip and external player hand-off checks, which carry the chosen subtitle.
# Whole production files; no app build, device, player, saved data or network.
# Usage: scripts/test-vortx-link.sh [path/to/vortx-link-vectors.json]
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

vectors="${1:-scripts/tests/fixtures/vortx-link-vectors.json}"
[[ -f "$vectors" ]] || fail "vectors file not found: $vectors"

mkdir -p app/build
dir=$(mktemp -d app/build/vortx-link.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

source=app/SourcesShared/VortXLink.swift
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -parse-as-library \
  -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  -module-cache-path "$dir/mc" \
  "$source" app/Tests/VortXLinkTests.swift -o "$dir/core"
"$dir/core" "$vectors"

# A linked episode is exact: the title page opens on it rather than moving on to the next unwatched one.
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -parse-as-library -swift-version 6 -module-cache-path "$dir/mc" \
  app/SourcesShared/AppleCWSeasonRolloverPolicy.swift app/Tests/DetailEpisodeTargetPolicyTests.swift -o "$dir/target"
"$dir/target"

# When a parked link's page shows on iPhone, iPad and Mac, under the Apple TV Kids rule, and how its sheet hands
# over between links.
admission=app/SourcesShared/VortXLinkAdmission.swift
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -module-cache-path "$dir/mc" \
  "$admission" app/SourcesShared/TopShelfPlan.swift app/SourcesShared/TopShelfSnapshot.swift \
  app/SourcesShared/LinkResolver.swift app/Tests/VortXLinkAdmissionTests.swift -o "$dir/admission"
"$dir/admission"

# The app targets compile the parser on every Apple platform; Lite builds it with the embedded server off.
check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -module-cache-path "$dir/mc" -target "$target" "$@" "$source" "$admission" \
    app/SourcesShared/TopShelfPlan.swift app/SourcesShared/TopShelfSnapshot.swift app/SourcesShared/LinkResolver.swift
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0

# Xcode 26.6 rejects an untyped closure in a conditional or a nil-coalescing default.
if grep -nE '\? nil : \{|\?\? \{' "$source" "$admission" app/Tests/VortXLinkTests.swift \
  app/Tests/VortXLinkAdmissionTests.swift app/SourcesiOS/iOSDeepLinkHost.swift app/SourcesTV/DeepLinkRouter.swift \
  app/SourcesiOS/VortXiOSApp.swift; then
  fail "untyped closure that Xcode 26.6 rejects"
fi

# Infuse gets the chosen subtitle through its documented `sub` parameter, beside the existing round trip.
bash scripts/test-infuse-return.sh
echo "vortx link: vectors replayed; type-checked on tvOS, tvOS Lite, iOS and macOS; Infuse hand-off checked"
