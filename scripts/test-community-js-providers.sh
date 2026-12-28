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
# Model a machine that has already slept. The bridge clock advances across
# sleep, while a Swift systemUptime reading would be hours behind it.
cat > "$work/after-sleep.h" <<'EOF'
#include <time.h>
static int after_sleep_clock(clockid_t id, struct timespec *value) {
    int status = clock_gettime(id, value);
    if (status == 0 && id == CLOCK_MONOTONIC) value->tv_sec += 4 * 60 * 60;
    return status;
}
#define clock_gettime after_sleep_clock
EOF
for mode in debug release; do
    out="$work/$mode"
    mkdir -p "$out/jsproviders"
    cp app/Resources/jsproviders/{cheerio.bundle,crypto-js.min,runtime-preamble}.js "$out/jsproviders/"
    if [[ $mode == debug ]]; then copt=-O0; sopt=-Onone; else copt=-Os; sopt=-O; fi
    for name in quickjs cutils libregexp libunicode dtoa VortXQuickJSBridge; do
        set --
        if [[ $name == VortXQuickJSBridge && $mode == debug ]]; then
            set -- -include "$work/after-sleep.h"
        fi
        xcrun clang -std=gnu11 "$copt" "$@" -DCONFIG_VERSION="\"$version\"" -I"$q" \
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
# Source publication and revocation use injected providers and a local fixture store.
xcrun swiftc -swift-version 5 -warnings-as-errors \
    app/SourcesShared/{VortxNativeBootstrapArchive,SourceSettlementPolicy}.swift \
    "$js"/{JSProviderManifest,JSProviderURLPolicy,JSProviderSource}.swift \
    app/Tests/JSProviderSourceAdmissionTests.swift -o "$work/source-admission"
"$work/source-admission"
