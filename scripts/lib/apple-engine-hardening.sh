#!/usr/bin/env bash
# Recipe 1. Keep all intermediate and unstripped objects outside the kit.
# Only the reviewed public C ABI is visible. Optional runtime entry points
# resolved by name in a shipping build are deliberately unavailable here.

apple_engine_slices() { # macOS only, kernel only
    local section=ios-tvos
    [[ "$2" == 0 ]] || section=macos
    if [[ "$1" == 0 ]]; then
        cat <<SLICES
aarch64-apple-ios iphoneos ios 16.0 ios-arm64 $section
aarch64-apple-ios-sim iphonesimulator ios-simulator 16.0 ios-arm64-simulator $section
aarch64-apple-tvos appletvos tvos 18.0 tvos-arm64 $section
aarch64-apple-tvos-sim appletvsimulator tvos-simulator 18.0 tvos-arm64-simulator $section
SLICES
    fi
    echo 'aarch64-apple-darwin macosx macos 14.0 macos-arm64 macos'
}

apple_prepare_abi() { # scripts, exports, source header, public header, fresh private directory
    local scripts="$1" exports="$2" source="$3" public="$4" work="$5" section digest
    local header="$work/Headers/vortx/vortx_ffi.h"
    mkdir -p "$work/Headers/vortx" || return 1
    cp "$exports" "$work/exports.txt" && cp "$public" "$header" || return 1
    # Hash the parsed names in order, one LF per name. A same-count swap
    # must fail even if both sections and a matching header were supplied.
    for section in ios-tvos macos; do
        case "$section" in
            ios-tvos) digest=5e05366059264152013f7ee758bdae2331a112748e56c1a22ee05f7b609042f4 ;; # 24
            macos) digest=2356b602929c676cfb57c76b29456a30537f20f29e22239789345b788fc1e0ac ;; # 20
        esac
        python3 -IB "$scripts/engine_bundle.py" exports "$work/exports.txt" --section "$section" \
            > "$work/$section.names" || return 1
        [[ "$(shasum -a 256 < "$work/$section.names" | awk '{print $1}')" == "$digest" ]] || return 1
        sed 's/^/_/' "$work/$section.names" > "$work/$section.exports" || return 1
    done
    python3 -IB "$scripts/generate-public-engine-header.py" --private "$source" \
        --exports "$work/exports.txt" --check "$header" || return 1
    bash "$scripts/check-public-engine-header.sh" "$source" "$header" "$work/exports.txt" || return 1
    cat > "$work/Headers/vortx/module.modulemap" <<'MODULE'
module VortxEngine {
    header "vortx_ffi.h"
    export *
}
MODULE
}

apple_check_exports() { # Mach-O object or archive, exact linker names
    local found expected
    expected="$(LC_ALL=C sort "$2")" || return 1
    found="$(xcrun nm -m -gU "$1" | awk '/ external / { if (/private external/) exit 1; print $NF }' | LC_ALL=C sort)" || return 1
    [[ -n "$expected" && "$found" == "$expected" ]]
}

# nm -m -p preserves nlist order. Darwin writes anonymous local anchors
# using the one-based entry number and marks some former private definitions.
# That marker is valid only on these exact non-external object rows.
apple_check_symbol_rows() {
    awk -v kind="$1" '
        /non-external/ {
            if ($3 != "non-external" || length($1) != 16 || $1 !~ /^[0-9a-fA-F]+$/ ||
                $2 !~ /^\([_a-zA-Z0-9]+,[_a-zA-Z0-9]+\)$/) exit 1
            if (kind != "object") exit 1
            if (NF == 4 && $NF ~ /^[Ll](tmp|BB|BE)[0-9_]+$/) next
            note = ""
            for (i = 4; i < NF; i++) note = note " " $i
            former = " (was a private external)"
            keep = " [no dead strip]"
            if ($NF == sprintf("LC%03d", NR)) {
                if ($2 != "(__TEXT,__cstring)" || note != former) exit 1
            } else if ($NF != sprintf("l%03d", NR) ||
                       (note != "" && note != former && note != keep && note != (former keep))) exit 1
            next
        }
        /private external/ {exit 1}
    '
}

apple_check_stripped() {
    xcrun nm -ap "$1" | awk '/ (OSO|SO) / {exit 1}' || return 1
    xcrun nm -m -p "$1" | apple_check_symbol_rows "${2:-executable}" ||
        { echo 'Unexpected symbol in stripped Apple input.' >&2; return 1; }
    xcrun otool -l "$1" | awk '$1=="cmd" && $2=="LC_CODE_SIGNATURE" {exit 1} $1=="segname" && $2=="__DWARF" {exit 1}'
}

apple_text_size() {
    # A relocatable object may have an anonymous segment. Read the section
    # record itself rather than guessing which display format size will use.
    xcrun otool -l "$1" | awk '
        $1=="sectname" {text=($2=="__text"); next}
        text && $1=="segname" {text=($2=="__TEXT"); next}
        text && $1=="size" {bytes=$2; n++; text=0}
        END {
            if (n!=1 || bytes !~ /^0x[0-9a-fA-F]+$/ || bytes ~ /^0x0+$/) exit 1
            print bytes
        }
    '
}

apple_engine_localize() { # original archive, fresh slice directory, literal linker list, ld platform options
    local archive="$1" out="$2" exports="$3" before after
    local keep="$out/vortx_ffi_localized.unstripped.o" object="$out/vortx_ffi_localized.o"
    shift 3
    [[ -s "$archive" && -s "$exports" ]] || return 1
    awk '!/^_vortx_[a-z0-9_]+$/ || seen[$0]++ {exit 1}' "$exports" || return 1
    xcrun ld -r "$@" -all_load "$archive" -exported_symbols_list "$exports" -o "$keep" || return 1
    xcrun ld -r -x -S "$@" -all_load "$archive" -exported_symbols_list "$exports" -o "$object" || return 1
    # Partial links can still carry local names needed for atom boundaries.
    # Strip the staged object only. Keep the original local map for review.
    xcrun strip -x -S "$object" || return 1
    apple_check_exports "$object" "$exports" && apple_check_stripped "$object" object || return 1
    before="$(apple_text_size "$keep")" && after="$(apple_text_size "$object")" || return 1
    [[ "$before" == "$after" ]] || return 1
    ZERO_AR_DATE=1 xcrun libtool -static -o "$out/libvortx_ffi.a" "$object" || return 1
    apple_check_exports "$out/libvortx_ffi.a" "$exports"
}

# nm -a -x includes STABS that nm -m hides. The linked executable must
# contain only external undefined imports and external section definitions.
apple_check_daemon_rows() {
    awk '
        NF == 0 {next}
        NF != 6 || length($1) != 16 || $1 !~ /^[0-9a-fA-F]+$/ {exit 1}
        $2 == "01" && $3 == "00" && $1 == "0000000000000000" {next}
        tolower($2) == "0f" && $3 ~ /^[0-9a-fA-F][0-9a-fA-F]$/ && $3 != "00" {defined++; next}
        {exit 1}
        END {if (!defined) exit 1}
    '
}

apple_stage_daemon() { # linked input, staged output, separate private original
    [[ -s "$1" && ! -e "$2" && ! -L "$2" && ! -e "$3" && ! -L "$3" ]] || return 1
    # Strip at final link. A subsequent Darwin strip can introduce N_OPT.
    cp "$1" "$3" || return 1
    xcrun nm -a -x -p "$3" | apple_check_daemon_rows || return 1
    apple_check_stripped "$3" || return 1
    xcrun nm -m -gU "$3" | awk '/ external / {if ($NF=="_main") main++; else if ($NF!="__mh_execute_header") bad=1} END {exit bad || main!=1}' || return 1
    xcrun otool -l "$3" | awk '
        $1=="cmd" && $2=="LC_BUILD_VERSION" {n++}
        $1=="platform" && ($2=="MACOS" || $2=="1") {mac++}
        $1=="minos" && $2=="14.0" {floor++}
        END {exit n!=1 || mac!=1 || floor!=1}
    ' || return 1
    cp "$3" "$2" && chmod 755 "$2" && cmp -s "$3" "$2"
}

apple_engine_framework() { # private intermediate directory, fresh kit, macOS only, kernel only, xcodebuild inputs
    local work="$1" output="$2/VortxEngine.xcframework" mac="$3" kernel="$4"
    local triple sdk platform floor slice section count=0
    shift 4
    xcodebuild -create-xcframework "$@" -output "$output" || return 1
    python3 -IB - "$output/Info.plist" <<'PY' || return 1
import pathlib, plistlib, sys
path = pathlib.Path(sys.argv[1])
path.write_bytes(plistlib.dumps(plistlib.loads(path.read_bytes()), sort_keys=True))
PY
    while read -r triple sdk platform floor slice section; do
        cmp -s "$work/Headers/vortx/vortx_ffi.h" "$output/$slice/Headers/vortx/vortx_ffi.h" || return 1
        cmp -s "$work/Headers/vortx/module.modulemap" "$output/$slice/Headers/vortx/module.modulemap" || return 1
        cmp -s "$work/VortxEngine/$triple/libvortx_ffi.a" "$output/$slice/libvortx_ffi.a" || return 1
        apple_check_exports "$output/$slice/libvortx_ffi.a" "$work/$section.exports" || return 1
        count=$((count + 1))
    done < <(apple_engine_slices "$mac" "$kernel")
    [[ "$count" == 5 && "$mac" == 0 || "$count" == 1 && "$mac" == 1 ]]
}

# Give tentative C definitions their own zeroed storage before ld -r. The
# target-specific cc-rs variable never affects host tools or another slice.
apple_target_cargo() ( # Rust target, slice mode, Cargo arguments
    export "CFLAGS_${1//-/_}=-fno-common"
    mode="$2"
    shift 2
    # Compile out server trace metadata only in the contributor artifacts.
    # The kernel does not link the server or inherit its feature selection.
    case "$mode" in
        ios-tvos)
            cargo "$@" --no-default-features --lib -p vortx-ffi -p vortx-streaming-server \
                --features vortx-ffi/server,vortx-ffi/resource-host,vortx-streaming-server/contributor,tracing/release_max_level_off ;;
        macos)
            cargo "$@" --no-default-features -p vortx-ffi --features resource-host ;;
        daemon)
            cargo "$@" --features vortx-streaming-server/contributor,tracing/release_max_level_off -- \
                -C link-arg=-Wl,-no_adhoc_codesign -C link-arg=-Wl,-exported_symbol,_main -C link-arg=-Wl,-x,-S ;;
        *) return 1 ;;
    esac
)

# Run only from the clean environment set up by the explicit CLI.
apple_contributor_build() {
    app="${scripts%/*}"
    source "$scripts/native-engine-recipe.sh"
    source "$scripts/resolve-native-engine.sh"
    source "$scripts/native-rust-toolchain-env.sh"

    fail() { echo "Apple contributor build stopped ($1)." >&2; exit 1; }
    usage() {
        echo 'Usage: build-contributor-apple-engine.sh --recipe 1 --exports FILE --public-header FILE --engine-revision SHA --output-root DIR --prelocalize-root DIR --target-dir DIR [--no-server] [--macos-only]' >&2
        exit 2
    }
    recipe= revision= exports= public= output= work= target=
    mac=0 kernel=0 seen=' '
    while (( $# )); do
        [[ "$seen" != *" $1 "* ]] || usage
        seen+="$1 "
        case "$1" in
            --macos-only) mac=1; shift; continue ;;
            --no-server) kernel=1; shift; continue ;;
        esac
        [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || usage
        case "$1" in
            --recipe) recipe="$2" ;;
            --exports) exports="$2" ;;
            --public-header) public="$2" ;;
            --engine-revision) revision="$2" ;;
            --output-root) output="$2" ;;
            --prelocalize-root) work="$2" ;;
            --target-dir) target="$2" ;;
            *) usage ;;
        esac
        shift 2
    done
    [[ "${recipe:-}" == "$VORTX_ENGINE_RECIPE" && "${revision:-}" =~ ^[0-9a-f]{40}$ &&
       -n "${exports:-}" && -n "${public:-}" && -n "${output:-}" && -n "${work:-}" && -n "${target:-}" ]] || usage
    [[ -n "${VORTX_ENGINE_DIR:-}" && -f "$exports" && ! -L "$exports" && -f "$public" && ! -L "$public" ]] || fail inputs
    engine="$(resolve_native_engine "$app" ffi 2>/dev/null)" || fail workspace
    [[ "$engine" == "$VORTX_ENGINE_DIR" ]] || fail workspace
    flags="$(vortx_engine_rustflags "$engine")" || fail 'noncanonical remap root'
    engine_root="$(git -C "$engine" rev-parse --show-toplevel 2>/dev/null)" || fail workspace
    [[ "$engine" == "$engine_root" || "$engine" == "$engine_root/vortx-core" ]] || fail workspace
    private_header="$engine/crates/ffi/include/vortx_ffi.h"
    toolchain=nightly-2026-12-13
    check_engine() {
        local status required
        [[ "$(git -C "$engine" rev-parse HEAD)" == "$revision" ]] || return 1
        status="$(git -C "$engine" status --porcelain --untracked-files=all)" || return 1
        [[ -z "$status" ]] || return 1
        for required in Cargo.toml Cargo.lock rust-toolchain.toml crates/ffi/Cargo.toml \
            crates/ffi/include/vortx_ffi.h crates/streaming-server/Cargo.toml; do
            [[ -f "$engine/$required" && ! -L "$engine/$required" ]] || return 1
            git -C "$engine" ls-files --error-unmatch -- "$required" >/dev/null || return 1
        done
        grep -Fxq "channel = \"$toolchain\"" "$engine/rust-toolchain.toml"
    }
    check_engine 2>/dev/null || fail 'engine identity'
    for root in "$output" "$work" "$target"; do
        parent="${root%/*}"
        [[ "$root" == /* && "$root" != */ && "$root" != "$app"/* && "$root" != "$engine_root"/* &&
           -d "$parent" && "$(cd "$parent" && pwd -P)" == "$parent" && ! -e "$root" && ! -L "$root" ]] || fail 'fresh external roots required'
    done
    [[ "$target" != *[[:space:][:cntrl:]=]* ]] || fail 'invalid target directory'
    [[ "$output" != "$work" && "$output" != "$target" && "$target" != "$work" ]] || fail 'overlapping roots'
    mkdir -m 700 "$work" "$target" || fail 'claim private roots'
    # Tool diagnostics can contain source locations. Keep them with the private objects.
    exec 3>&2
    exec >>"$work/build.log" 2>&1
    phase=inputs
    trap 'echo "Apple contributor build failed during $phase. Inspect the private build log." >&3' ERR
    apple_prepare_abi "$scripts" "$exports" "$private_header" "$public" "$work"
    export CARGO_NET_OFFLINE=true RUSTUP_AUTO_INSTALL=0 CARGO_TARGET_DIR="$target"
    export RUSTFLAGS="$flags --remap-path-prefix=$target=/vortx-build" CARGO_PROFILE_RELEASE_STRIP=none
    export TVOS_DEPLOYMENT_TARGET=18.0 IPHONEOS_DEPLOYMENT_TARGET=16.0 MACOSX_DEPLOYMENT_TARGET=14.0
    phase=toolchain
    llvm="$(native_rust_llvm_library_path "$toolchain")"
    cd "$engine"
    kit="$work/staging"
    mkdir "$kit"
    libraries=()
    while read -r triple sdk platform floor slice section; do
        phase="$slice compilation"
        sdkroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
        version="$(xcrun --sdk "$sdk" --show-sdk-version)"
        CARGO_PROFILE_RELEASE_PANIC=abort DYLD_LIBRARY_PATH="$llvm" SDKROOT="$sdkroot" \
            apple_target_cargo "$triple" "$section" "+$toolchain" build --offline --locked -Z build-std=std,panic_abort \
            --manifest-path "$engine/Cargo.toml" --target "$triple" --target-dir "$target" --release
        phase="$slice localization"
        out="$work/VortxEngine/$triple"
        mkdir -p "$out"
        cp "$target/$triple/release/libvortx_ffi.a" "$out/prelocalize.a"
        apple_engine_localize "$out/prelocalize.a" "$out" "$work/$section.exports" \
            -arch arm64 -platform_version "$platform" "$floor" "$version"
        libraries+=(-library "$out/libvortx_ffi.a" -headers "$work/Headers")
    done < <(apple_engine_slices "$mac" "$kernel")
    phase=framework
    apple_engine_framework "$work" "$kit" "$mac" "$kernel" "${libraries[@]}"
    phase=daemon
    sdkroot="$(xcrun --sdk macosx --show-sdk-path)"
    daemon=vortx-streaming-server
    DYLD_LIBRARY_PATH="$llvm" SDKROOT="$sdkroot" \
        apple_target_cargo aarch64-apple-darwin daemon "+$toolchain" rustc --offline --locked \
            --manifest-path "$engine/Cargo.toml" --target aarch64-apple-darwin --target-dir "$target" --release \
            -p "$daemon" --bin "$daemon"
    apple_stage_daemon "$target/aarch64-apple-darwin/release/$daemon" "$kit/$daemon" "$work/$daemon.linked"
    phase=validation
    check_engine
    python3 -IB "$scripts/generate-public-engine-header.py" --private "$private_header" \
        --exports "$work/exports.txt" --check "$work/Headers/vortx/vortx_ffi.h"
    # Install only the two checked outputs. No private archive, log or build receipt
    # belongs in the distribution tree. Licensing and disclosure are separate gates.
    mkdir -m 700 "$output"
    mv "$kit/VortxEngine.xcframework" "$kit/$daemon" "$output/"
    echo 'Apple contributor inputs staged for independent verification.' >&3
}
