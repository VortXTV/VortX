#!/bin/bash
# Run the actual Swift/C provider bridge and bundled libraries entirely offline.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=${RUNNER_TEMP:-"$PWD/_build"}
mkdir -p "$scratch"
work=$(mktemp -d "$scratch/provider-proof.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
js=app/SourcesShared/JSProviders
q="$js/QuickJS"
version=$(cat "$q/VERSION")
(cd "$q" && shasum -a 256 -c SHA256SUMS)
for mode in debug release; do
    out="$work/$mode"
    mkdir -p "$out/jsproviders"
    cp app/Resources/jsproviders/{cheerio.bundle,crypto-js.min,runtime-preamble}.js "$out/jsproviders/"
    if [[ $mode == debug ]]; then copt=-O0; sopt=-Onone; else copt=-Os; sopt=-O; fi
    for name in quickjs cutils libregexp libunicode dtoa VortXQuickJSBridge; do
        xcrun clang -std=gnu11 "$copt" -DCONFIG_VERSION="\"$version\"" -I"$q" \
            -c "$q/$name.c" -o "$out/$name.o"
    done
    xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors "$sopt" \
        -import-objc-header "$q/VortXQuickJSBridge.h" \
        app/SourcesShared/VortxNativeBootstrapArchive.swift \
        "$js"/{JSProviderURLPolicy,JSProviderManifest,JSProviderStreamMapping,JSProviderRuntime}.swift \
        app/Tests/CommunityJSProviderFunctionalProofTests.swift "$out"/*.o -o "$out/provider-proof"
    echo "Checking the $mode provider runtime"
    "$out/provider-proof"
done
