#!/usr/bin/env bash
# Compile the host policy and its public resource values only. No native library or network.
set -euo pipefail
cd "$(dirname "$0")/.."
root="${VORTX_TEST_SCRATCH:-$PWD/app/build}"
mkdir -p "$root"
out=$(mktemp -d "$root/focused-source-lookup.XXXXXX")
trap 'rm -rf "$out"' EXIT
{
    echo 'import Foundation'
    sed -n '/^enum VortxNativeError:/,/^}/p' app/SourcesShared/VortxNativeRuntime.swift
    sed -n '/^indirect enum VortxJSON:/,/^struct VortxResourceSnapshot:/{ /^struct VortxResourceSnapshot:/!p; }' app/SourcesShared/VortxResourceBridge.swift
    sed -n '/^enum VortxProviderLegPolicy {/,/^actor VortxNativeSession {/{ /^actor VortxNativeSession {/!p; }' app/SourcesShared/VortxNativeSession.swift
} > "$out/Policy.swift"
swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors \
    -j 1 -num-threads 1 "$out/Policy.swift" app/SourcesShared/FocusedSourceLookup.swift \
    app/Tests/FocusedSourceLookupTests.swift -o "$out/test"
"$out/test"
