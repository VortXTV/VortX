#!/usr/bin/env bash
set -euo pipefail
# Usage: verify-native-engine-abi.sh apple <xcframework> [resource-host|owner-history|protected-server|protected-recovery]
#        verify-native-engine-abi.sh android <libvortx_ffi.so> [resource-host|owner-history|protected-server|protected-recovery]
# owner-history includes every existing state/resource-host requirement on BOTH platforms.
# It gates artifact availability only; it never enables an app/runtime routing flag.
platform="${1:?platform required}" artifact="${2:?artifact required}" mode="${3:-state}"
# Protected server builds retain the complete owner-history surface.
protected_server=0
protected_recovery=0
if [[ "$mode" == protected-recovery ]]; then
    protected_recovery=1
    mode=protected-server
fi
if [[ "$mode" == protected-server ]]; then
    protected_server=1
    mode=owner-history
fi
[[ "$mode" == state || "$mode" == resource-host || "$mode" == owner-history ]] || { echo "invalid ABI mode" >&2; exit 1; }
state_symbols=(vortx_init_runtime vortx_init_from_state_json vortx_dispatch_json vortx_resolve_json vortx_get_state_json vortx_get_state_delta_json vortx_string_free vortx_engine_free)
resource_symbols=(vortx_resource_host_abi_version vortx_resource_host_new vortx_resource_host_load_json vortx_resource_host_free vortx_cancel_new vortx_cancel_cancel vortx_cancel_free)
owner_history_symbols=(vortx_owner_history_canonicalize_evidence_json vortx_owner_history_session_open vortx_owner_history_session_fork vortx_owner_history_session_json vortx_owner_history_session_free)
if [[ "$platform" == apple || "$platform" == apple-macos-arm64-staged ]]; then
    if [[ "$platform" == apple-macos-arm64-staged ]]; then
        [[ -d "$artifact/macos-arm64" && ! -L "$artifact/macos-arm64" ]] || { echo "missing staged macos-arm64 slice" >&2; exit 1; }
        [[ "$(find "$artifact" -type f -name libvortx_ffi.a | wc -l | tr -d ' ')" == 1 ]] || { echo "staged ABI check requires exactly one regular archive" >&2; exit 1; }
        [[ -z "$(find "$artifact" -type l -print -quit)" ]] || { echo "staged ABI tree may not contain symlinks" >&2; exit 1; }
        [[ "$mode" == resource-host ]] || { echo "staged macOS mode requires resource-host ABI" >&2; exit 1; }
        archives=("$artifact/macos-arm64/libvortx_ffi.a")
    else
        archives=("$artifact"/*/libvortx_ffi.a)
    fi
    count=0
    for archive in "${archives[@]}"; do
        [[ -f "$archive" ]] || continue
        count=$((count + 1))
        header="$(dirname "$archive")/Headers/vortx/vortx_ffi.h"
        [[ -f "$header" ]] || { echo "missing native header: $header" >&2; exit 1; }
        # -j also prints member labels and includes N_PEXT definitions. Only
        # ordinary external definitions are the shared link-visible ABI.
        exports=$(nm -m -gU "$archive" | awk '/ external / && !/ private external / { print $NF }')
        unexpected=$(printf '%s\n' "$exports" | sed '/^_vortx_/d; /^$/d')
        [[ -z "$unexpected" ]] || { echo "unexpected public native exports (names withheld)" >&2; exit 1; }
        slice="$(basename "$(dirname "$archive")")"
        case "$slice" in
            ios-arm64) sdk=iphoneos; target=arm64-apple-ios16.0 ;;
            ios-arm64-simulator) sdk=iphonesimulator; target=arm64-apple-ios16.0-simulator ;;
            tvos-arm64) sdk=appletvos; target=arm64-apple-tvos18.0 ;;
            tvos-arm64-simulator) sdk=appletvsimulator; target=arm64-apple-tvos18.0-simulator ;;
            macos-arm64) sdk=macosx; target=arm64-apple-macos14.0 ;;
            *) echo "unsupported Apple native slice: $slice" >&2; exit 1 ;;
        esac
        sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
        expected=("${state_symbols[@]}")
        [[ "$mode" == state ]] || expected+=("${resource_symbols[@]}")
        [[ "$mode" != owner-history ]] || expected+=("${owner_history_symbols[@]}")
        if [[ "$protected_server" == 1 && "$slice" != macos-arm64 ]]; then
            expected+=(vortx_server_protected_v1)
            if [[ "$protected_recovery" == 1 ]]; then
                expected+=(vortx_server_protected_capabilities_v1 vortx_server_recovery_control_v1 vortx_server_recover_file_v1)
            fi
        fi
        for symbol in "${expected[@]}"; do
            printf '%s\n' "$exports" | grep -Fxq "_$symbol" || { echo "missing export $symbol: $archive" >&2; exit 1; }
            # A present symbol with an absent header is still unusable from Swift.
            printf 'void probe(void) { (void)&%s; }\n' "$symbol" |
                xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sysroot" \
                    -Werror -fsyntax-only -x c -include "$header" -
        done
    done
    if [[ "$platform" == apple-macos-arm64-staged ]]; then
        [[ "$count" == 1 ]] || { echo "expected exactly one staged macOS native slice; found $count" >&2; exit 1; }
    else
        [[ "$count" == 5 ]] || { echo "expected five Apple native slices; found $count" >&2; exit 1; }
    fi
elif [[ "$platform" == android ]]; then
    readelf="${READELF:-llvm-readelf}"
    exports=$($readelf --dyn-syms --wide "$artifact")
    expected=(nativeInitRuntime nativeInitFromStateJson nativeDispatchJson nativeResolveJson nativeGetStateJson nativeGetStateDeltaJson nativeEngineFree)
    [[ "$mode" == state ]] || expected+=(nativeResourceHostAbiVersion nativeResourceHostNew nativeResourceHostLoadJson nativeResourceHostFree nativeCancelNew nativeCancelCancel nativeCancelFree)
    # Actual immutable JNI surface: canonicalizer + open/fork/request/close = FIVE functions.
    [[ "$mode" != owner-history ]] || expected+=(nativeOwnerHistoryCanonicalize nativeOwnerHistoryOpen nativeOwnerHistoryFork nativeOwnerHistoryRequest nativeOwnerHistoryClose)
    if [[ "$protected_server" == 1 ]]; then
        expected+=(nativeProtectedV1 nativeRecoverV1)
        [[ "$protected_recovery" != 1 ]] || expected+=(nativeProtectedCapabilitiesV1)
    fi
    for symbol in "${expected[@]}"; do
        case "$symbol" in
            nativeProtectedV1|nativeRecoverV1|nativeProtectedCapabilitiesV1) owner=VortxServer ;;
            *) owner=VortxCore ;;
        esac
        awk -v wanted="Java_com_vortx_android_engine_${owner}_$symbol" '$4 == "FUNC" && ($5 == "GLOBAL" || $5 == "WEAK") && ($6 == "DEFAULT" || $6 == "PROTECTED") && $7 ~ /^[0-9]+$/ && $7 > 0 && $8 == wanted { found=1 } END { exit !found }' <<< "$exports" || {
            echo "missing JNI export $symbol: $artifact" >&2; exit 1;
        }
    done
else
    echo "unknown platform: $platform" >&2; exit 1
fi
echo "native $platform ${3:-state} ABI verified"
