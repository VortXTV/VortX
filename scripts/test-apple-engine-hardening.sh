#!/usr/bin/env bash
# Offline. Retain the synthetic kit for separate archive and disclosure checks
# only when VORTX_APPLE_FIXTURE_ROOT names a fresh absolute directory.
set -Eeuo pipefail
trap 'echo "Apple synthetic fixture stopped at line $LINENO." >&2' ERR
export LC_ALL=C
umask 077
scripts="$(cd "$(dirname "$0")" && pwd -P)"
source "$scripts/native-engine-recipe.sh"
source "$scripts/lib/apple-engine-hardening.sh"

if [[ -n "${VORTX_APPLE_FIXTURE_ROOT:-}" ]]; then
    root="$VORTX_APPLE_FIXTURE_ROOT"
    [[ "$root" = /* && ! -L "$root" ]] && mkdir "$root" || exit 1
else
    mkdir -p "$scripts/../app/build"
    root="$(mktemp -d "$scripts/../app/build/engine-fixture.XXXXXXXX")"
    trap 'rm -rf "$root"' EXIT
fi
root="$(cd "$root" && pwd -P)"
mkdir "$root"/{input,cargo,rustup,private,kit}
export CARGO_HOME="$root/cargo" RUSTUP_HOME="$root/rustup"
[[ "$VORTX_ENGINE_RECIPE" == 1 ]]
[[ "$(vortx_engine_rustflags "$root/input")" == "--remap-path-prefix=$root/input=/vortx-engine --remap-path-prefix=$root/cargo=/cargo --remap-path-prefix=$root/rustup=/rustup -Zlocation-detail=none" ]]
reject() {
    if (set -e; "$@") >/dev/null 2>&1; then
        echo "Unexpected acceptance of invalid fixture" >&2
        exit 1
    fi
}
mkdir "$root/bad path"
ln -s input "$root/indirect"
reject vortx_engine_rustflags "$root/bad path"
reject vortx_engine_rustflags "$root/indirect"
reject vortx_engine_rustflags "$CARGO_HOME"
reject bash "$scripts/build-contributor-apple-engine.sh" --recipe 0
reject bash "$scripts/build-contributor-apple-engine.sh" --recipe 1 --recipe 1
reject bash "$scripts/build-contributor-apple-engine.sh" --recipe 1 --exports ignored

# Supplying recipe in the environment must never opt the caller into a build.
status=0
env recipe=1 bash "$scripts/build-contributor-apple-engine.sh" \
    --engine-revision 0000000000000000000000000000000000000000 \
    --exports "$root/absent" --public-header "$root/absent" --output-root "$root/output" \
    --prelocalize-root "$root/pre" --target-dir "$root/target" >/dev/null 2>&1 || status=$?
[[ "$status" == 2 ]]

# Former-private annotations on anonymous locals are distinct from a
# private external. Both the section and the unsorted ordinal matter.
apple_check_symbol_rows object <<'NM'
0000000000000000 (__TEXT,__text) non-external l001
0000000000000004 (__TEXT,__cstring) non-external (was a private external) LC002
0000000000000008 (__TEXT,__text) non-external [no dead strip] l003
000000000000000c (__TEXT,__text) non-external (was a private external) [no dead strip] l004
NM
row='0000000000000000 (__TEXT,__text)'
reject apple_check_symbol_rows object <<< "$row private external l001"
reject apple_check_symbol_rows object <<< "$row non-external (was a private external) LC001"
reject apple_check_symbol_rows object <<< "$row non-external (was a private external) l002"
reject apple_check_symbol_rows object <<< "$row non-external (was a private external) named"
reject apple_check_symbol_rows object <<< "$row non-external unexpected l001"
reject apple_check_symbol_rows executable <<< "$row non-external (was a private external) l001"

# Use the production symbol spellings with trivial bodies. Include a real
# unlisted function, a local function and a non-ABI global in every input.
exports="$scripts/../engine-bundle/exports.txt"
python3 -IB "$scripts/engine_bundle.py" exports "$exports" --section ios-tvos > "$root/names"
awk '{print "int " $0 "(void);"}' "$root/names" > "$root/input/fixture.h"
echo 'int vortx_fixture_unlisted(void);' >> "$root/input/fixture.h"
python3 -IB "$scripts/generate-public-engine-header.py" --private "$root/input/fixture.h" \
    --exports "$exports" --out "$root/input/public.h"
apple_prepare_abi "$scripts" "$exports" "$root/input/fixture.h" "$root/input/public.h" "$root/private"
sed 's/^vortx_init_runtime$/vortx_fixture_unlisted/' "$exports" > "$root/replaced.txt"
mkdir "$root/bad" "$root/extra"
reject apple_prepare_abi "$scripts" "$root/replaced.txt" "$root/input/fixture.h" "$root/input/public.h" "$root/bad"
reject apple_prepare_abi "$scripts" "$exports" "$root/input/fixture.h" "$root/input/fixture.h" "$root/extra"

{
    echo 'static __attribute__((noinline)) int fixture_local(void) { return 9; }'
    echo 'int fixture_storage;'
    echo 'int fixture_other(void) { return fixture_storage + fixture_local(); }'
    echo 'int vortx_fixture_unlisted(void) { return fixture_local(); }'
    awk '{print "int " $0 "(void) { return fixture_local(); }"}' "$root/names"
} > "$root/input/source.c"
libraries=()
while read -r triple sdk platform floor slice section; do
    out="$root/private/VortxEngine/$triple"
    mkdir -p "$out"
    target="arm64-apple-${platform%-simulator}$floor"
    [[ "$platform" != *-simulator ]] || target+="-simulator"
    # Exercise the same per-target environment as Cargo without invoking Rust.
    (
        key="CFLAGS_${triple//-/_}"
        export "$key=-fcommon"
        cargo() {
            [[ "${!key}" == -fno-common ]] || return 1
            if [[ "$section" == ios-tvos ]]; then
                [[ "$*" == "build --offline --locked --no-default-features --lib -p vortx-ffi -p vortx-streaming-server --features vortx-ffi/server,vortx-ffi/resource-host,tracing/release_max_level_off" ]] || return 1
            else
                [[ "$*" == "build --offline --locked --no-default-features -p vortx-ffi --features resource-host" ]] || return 1
            fi
            xcrun --sdk "$sdk" clang -g -O0 -target "$target" "${!key}" \
                -c "$root/input/source.c" -o "$out/fixture.o"
        }
        apple_target_cargo "$triple" "$section" build --offline --locked
        [[ "${!key}" == -fcommon ]]
    )
    xcrun libtool -static -o "$out/input.a" "$out/fixture.o"
    apple_engine_localize "$out/input.a" "$out" "$root/private/$section.exports" \
        -arch arm64 -platform_version "$platform" "$floor" "$(xcrun --sdk "$sdk" --show-sdk-version)"
    before="$out/vortx_ffi_localized.unstripped.o"
    after="$out/vortx_ffi_localized.o"
    [[ "$(apple_text_size "$before")" == "$(apple_text_size "$after")" ]]
    xcrun nm -ap "$before" > "$out/before.nm"
    grep -q '_fixture_local' "$out/before.nm"
    xcrun nm -ap "$after" > "$out/after.nm"
    if grep -Eq ' (OSO|SO) |fixture_(local|unlisted|other|storage)' "$out/after.nm"; then exit 1; fi
    reject apple_check_stripped "$before" object
    xcrun nm -m -p "$after" | awk '
        / private external / {exit 1}
        / non-external / && $NF !~ /^[Ll](tmp|BB|BE)[0-9_]+$/ &&
            $NF != sprintf("l%03d", NR) && $NF != sprintf("LC%03d", NR) {exit 1}
    '
    xcrun nm -gjU "$after" | sort > "$out/actual"
    sort "$root/private/$section.exports" > "$out/expected"
    cmp "$out/expected" "$out/actual"
    members="$(xcrun ar -t "$out/libvortx_ffi.a" | sed '/^__.SYMDEF\( SORTED\)\{0,1\}$/d')"
    [[ "$members" == vortx_ffi_localized.o ]]
    libraries+=(-library "$out/libvortx_ffi.a" -headers "$root/private/Headers")
done < <(apple_engine_slices 0 0)
[[ "${#libraries[@]}" == 20 ]]
[[ "$(apple_engine_slices 0 1 | awk '$6=="macos" {n++} END {print n}')" == 5 ]]
[[ "$(apple_engine_slices 1 0 | awk '{print $5, $6}')" == "macos-arm64 macos" ]]
apple_engine_framework "$root/private" "$root/kit" 0 0 "${libraries[@]}"
reject apple_check_exports "$after" "$root/private/ios-tvos.exports"
(
    cargo() {
        [[ "$CFLAGS_aarch64_apple_darwin" == -fno-common &&
           "$*" == "rustc --offline --locked --features tracing/release_max_level_off -- -C link-arg=-Wl,-no_adhoc_codesign -C link-arg=-Wl,-exported_symbol,_main" ]]
    }
    apple_target_cargo aarch64-apple-darwin daemon rustc --offline --locked
)
cat > "$root/input/daemon.c" <<'C'
static __attribute__((noinline)) int fixture_local(void) { return 0; }
int main(void) { return fixture_local(); }
C
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -g -O0 -Wl,-no_adhoc_codesign \
    "$root/input/daemon.c" -o "$root/input/daemon"
daemon="$root/kit/vortx-streaming-server"
apple_strip_daemon "$root/input/daemon" "$daemon" "$root/private/vortx-streaming-server.unstripped"
cmp "$root/input/daemon" "$root/private/vortx-streaming-server.unstripped"
xcrun nm -ap "$daemon" > "$root/daemon.nm"
if grep -Eq ' (OSO|SO) |fixture_local' "$root/daemon.nm"; then exit 1; fi
xcrun otool -l "$daemon" | awk '$1=="minos" && $2=="14.0" {ok++} END {exit ok != 1}'
echo "Apple recipe 1 synthetic archive and daemon checks passed"
