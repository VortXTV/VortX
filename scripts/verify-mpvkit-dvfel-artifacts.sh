#!/usr/bin/env bash
# Verify the shipped MPVKit-DVFEL package by inspecting its framework contents.
#
# This gate intentionally does not trust archive freshness, release prose, or a checksum alone:
# it proves the actual local binary targets contain the FFmpeg 9 ABI and Dolby Vision splitter that
# the package manifest claims to provide, then delegates the existing per-slice TLS proof.
set -euo pipefail

PKG="${1:?usage: verify-mpvkit-dvfel-artifacts.sh <MPVKit-DVFEL-package-dir>}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARTIFACTS="$PKG/artifacts"

fail() {
  echo "MPVKit-DVFEL ARTIFACT VERIFY FAILED: $*" >&2
  exit 1
}

# The default contract stays compatible with the currently selected shipping package.
# A candidate must select this exact dependency profile; unknown arguments fail closed.
# The retired v3 through v7 profiles retain their frozen historical readers. They
# must fail before package checks or temporary files can dispatch a current reader.
if [ "${2:-}" = --dependency-profile ] &&
   [ "${3:-}" = native-upgrades-openssl410-v3 ]; then
  fail "historical v3 prototype requires its frozen historical verifier; select the explicit mpv042/ffmpeg91 v8 profile for new inputs"
fi
if [ "${2:-}" = --dependency-profile ] &&
   [ "${3:-}" = native-upgrades-openssl410-crypto-v4 ]; then
  fail "historical v4 prototype requires its frozen historical verifier; select the explicit mpv042/ffmpeg91 v8 profile for new inputs"
fi
if [ "${2:-}" = --dependency-profile ] &&
   [ "${3:-}" = native-upgrades-openssl410-crypto-subtitles-v5 ]; then
  fail "historical v5 prototype requires its frozen historical verifier; select the explicit mpv042/ffmpeg91 v8 profile for new inputs"
fi
if [ "${2:-}" = --dependency-profile ] &&
   [ "${3:-}" = native-upgrades-openssl410-crypto-subtitles-bluray150-v6 ]; then
  fail "historical v6 requires its frozen reader; select the explicit mpv042/ffmpeg91 v8 profile for new inputs"
fi
V7_PROFILE=native-upgrades-openssl410-crypto-subtitles-bluray150-freetype2150-libdovi340-v7
V8_PROFILE=native-upgrades-openssl411-crypto-subtitles-bluray150-freetype2150-libdovi340-mpv042-ffmpeg91-v8
if [ "${2:-}" = --dependency-profile ] && [ "${3:-}" = "$V7_PROFILE" ]; then
  fail "historical v7 requires the frozen reader at f3331dc72dd66a85e91c73b7ab396fbdec39a5a6; select the explicit mpv042/ffmpeg91 v8 profile for new inputs"
fi
DEPENDENCY_PROFILE=shipping
SHADERC_INPUTS=
OPENSSL_BUILDS=
CRYPTO_WORK=
if [ "$#" -eq 3 ] && [ "$2" = --dependency-profile ] &&
   [ "$3" = libplacebo-7.387.0-lcms2.20rc1-source-v1 ]; then
  DEPENDENCY_PROFILE="$3"
elif [ "$#" -eq 5 ] && [ "$2" = --dependency-profile ] &&
     [ "$3" = native-upgrades-dav1d154-shaderc20261-hb150-v2 ] &&
     [ "$4" = --shaderc-inputs ]; then
  DEPENDENCY_PROFILE="$3"
  SHADERC_INPUTS="$5"
  [ -n "$SHADERC_INPUTS" ] || fail "Shaderc original inputs are required"
elif [ "$#" -eq 7 ] && [ "$2" = --dependency-profile ] &&
     [ "$3" = native-upgrades-openssl410-v3 ] && [ "$4" = --shaderc-inputs ] &&
     [ "$6" = --openssl-builds ]; then
  DEPENDENCY_PROFILE="$3"
  SHADERC_INPUTS="$5"
  OPENSSL_BUILDS="$7"
  [ -n "$SHADERC_INPUTS" ] && [ -n "$OPENSSL_BUILDS" ] || fail "Dependency input receipts are required"
elif [ "$#" -eq 9 ] && [ "$2" = --dependency-profile ] &&
     { [ "$3" = native-upgrades-openssl410-crypto-v4 ] ||
       [ "$3" = "$V8_PROFILE" ]; } &&
     [ "$4" = --shaderc-inputs ] &&
     [ "$6" = --openssl-builds ] && [ "$8" = --crypto-work ]; then
  DEPENDENCY_PROFILE="$3"
  SHADERC_INPUTS="$5"
  OPENSSL_BUILDS="$7"
  CRYPTO_WORK="$9"
  [ -n "$SHADERC_INPUTS" ] && [ -n "$OPENSSL_BUILDS" ] && [ -n "$CRYPTO_WORK" ] ||
    fail "Shaderc, OpenSSL and crypto-chain inputs are required"
elif [ "$#" -ne 1 ]; then
  fail "usage: verify-mpvkit-dvfel-artifacts.sh PACKAGE [--dependency-profile FIXED_PROFILE [--shaderc-inputs DIRECTORY] [--openssl-builds FILE] [--crypto-work WORK]]"
fi

full_source_profile() {
  [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

[ -f "$PKG/Package.swift" ] || fail "missing package manifest: $PKG/Package.swift"
[ -d "$ARTIFACTS" ] || fail "missing artifact directory: $ARTIFACTS"

# Local targets are the only rebuilt pieces. Requiring each path prevents a package that happens
# to contain one valid framework from silently falling back to the old remote target set.
local_targets=(
  Libmpv-GPL Libavcodec-GPL Libavdevice-GPL Libavfilter-GPL Libavformat-GPL
  Libavutil-GPL Libswresample-GPL Libswscale-GPL Libplacebo
)
if [ "$DEPENDENCY_PROFILE" = libplacebo-7.387.0-lcms2.20rc1-source-v1 ]; then
  local_targets+=(lcms2)
elif [ "$DEPENDENCY_PROFILE" = native-upgrades-dav1d154-shaderc20261-hb150-v2 ]; then
  local_targets+=(lcms2 Libdav1d)
elif [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-v3 ]; then
  local_targets+=(lcms2 Libdav1d Libssl Libcrypto)
elif [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-crypto-v4 ]; then
  local_targets+=(lcms2 Libdav1d Libssl Libcrypto gmp nettle hogweed gnutls Libsmbclient)
elif full_source_profile; then
  local_targets+=(lcms2 Libdav1d Libssl Libcrypto gmp nettle hogweed gnutls Libsmbclient Libunibreak Libfribidi Libharfbuzz Libbluray Libfreetype Libdovi)
fi
for target in "${local_targets[@]}"; do
  grep -Fq "name: \"$target\"" "$PKG/Package.swift" || fail "manifest is missing local target $target"
  grep -Fq "path: \"artifacts/$target.xcframework\"" "$PKG/Package.swift" ||
    fail "manifest does not bind $target to its local artifact"
  [ -d "$ARTIFACTS/$target.xcframework" ] || fail "missing local framework $target.xcframework"
done

SLICES=(
  ios-arm64
  ios-arm64_x86_64-simulator
  tvos-arm64_arm64e
  tvos-arm64_x86_64-simulator
  macos-arm64_x86_64
)

framework_binary() {
  case "$1" in
    Libmpv-GPL) echo Libmpv ;;
    Libavcodec-GPL) echo Libavcodec ;;
    Libavdevice-GPL) echo Libavdevice ;;
    Libavfilter-GPL) echo Libavfilter ;;
    Libavformat-GPL) echo Libavformat ;;
    Libavutil-GPL) echo Libavutil ;;
    Libswresample-GPL) echo Libswresample ;;
    Libswscale-GPL) echo Libswscale ;;
    Libplacebo) echo Libplacebo ;;
    *) fail "unknown local framework $1" ;;
  esac
}

version_major_pattern() {
  case "$1" in
    Libavcodec-GPL) echo '^[[:space:]]*#define[[:space:]]+LIBAVCODEC_VERSION_MAJOR[[:space:]]+63([[:space:]]|$)' ;;
    Libavformat-GPL) echo '^[[:space:]]*#define[[:space:]]+LIBAVFORMAT_VERSION_MAJOR[[:space:]]+63([[:space:]]|$)' ;;
    Libmpv-GPL) echo '' ;;
    *) fail "unknown FFmpeg version target $1" ;;
  esac
}

# Both releases use major 63. The n9.1 codec and container ABIs advance independently.
version_macro_matches() {
  local file="$1" name="$2" value="$3"
  [ "$(grep -Ec "^[[:space:]]*#[[:space:]]*define[[:space:]]+$name([[:space:]]|$)" "$file")" = 1 ] &&
    grep -Eq "^[[:space:]]*#[[:space:]]*define[[:space:]]+$name[[:space:]]+$value([[:space:]]|$)" "$file"
}

verify_ffmpeg_maintenance() {
  local target="$1" headers="$2" slice="$3" prefix candidate minor=1 micro=102
  case "$target" in
    Libavcodec-GPL) prefix=LIBAVCODEC ;;
    Libavformat-GPL) prefix=LIBAVFORMAT ;;
    *) fail "unknown maintenance target $target" ;;
  esac
  if [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
    if [ "$target" = Libavcodec-GPL ]; then minor=24; else minor=16; fi
    micro=100
  fi
  while IFS= read -r candidate; do
    if grep -Eq "^[[:space:]]*#define[[:space:]]+${prefix}_VERSION_MINOR[[:space:]]+$minor([[:space:]]|$)" "$candidate" &&
       grep -Eq "^[[:space:]]*#define[[:space:]]+${prefix}_VERSION_MICRO[[:space:]]+$micro([[:space:]]|$)" "$candidate"; then
      return 0
    fi
  done < <(find "$headers" -type f -name 'version.h' | LC_ALL=C sort)
  fail "$target/$slice does not declare required FFmpeg ABI 63.$minor.$micro"
}

expected_arches() {
  case "$1" in
    ios-arm64) echo 'arm64' ;;
    ios-arm64_x86_64-simulator) echo 'arm64 x86_64' ;;
    tvos-arm64_arm64e) echo 'arm64 arm64e' ;;
    tvos-arm64_x86_64-simulator) echo 'arm64 x86_64' ;;
    macos-arm64_x86_64) echo 'arm64 x86_64' ;;
    *) fail "unknown XCFramework slice $1" ;;
  esac
}

normalize_arches() {
  # lipo's order is not a package contract; the set is. Sort both sides before comparing so a
  # slice with an extra architecture cannot pass merely because it has at least one expected arch.
  printf '%s\n' $1 | LC_ALL=C sort | paste -sd' ' -
}

verify_arches() {
  local binary="$1" slice="$2" actual expected
  actual="$(lipo -archs "$binary")" || fail "cannot enumerate architectures in $binary"
  [ -n "$actual" ] || fail "no architectures found in $binary"
  expected="$(expected_arches "$slice")"
  [ "$(normalize_arches "$actual")" = "$(normalize_arches "$expected")" ] ||
    fail "$binary has architectures [$actual], expected exactly [$expected]"
}

if command -v xcrun >/dev/null 2>&1; then
  NM=(xcrun nm)
else
  NM=(nm)
fi
command -v lipo >/dev/null 2>&1 || fail "lipo is required to inspect every framework architecture"

for target in Libavcodec-GPL Libavformat-GPL Libmpv-GPL; do
  binary_name="$(framework_binary "$target")"
  pattern="$(version_major_pattern "$target")"
  framework="$ARTIFACTS/$target.xcframework"
  for slice in "${SLICES[@]}"; do
    slice_root="$framework/$slice/${binary_name}.framework"
    binary="$slice_root/$binary_name"
    headers="$slice_root/Headers"
    [ -f "$binary" ] || fail "missing $target binary in slice $slice"
    [ -d "$headers" ] || fail "missing $target headers in slice $slice"
    verify_arches "$binary" "$slice"

    if [ -n "$pattern" ]; then
      version_header=""
      while IFS= read -r candidate; do
        if grep -Eq "$pattern" "$candidate"; then
          version_header="$candidate"
          break
        fi
      done < <(find "$headers" -type f \( -name 'version_major.h' -o -name 'version.h' \) | LC_ALL=C sort)
      [ -n "$version_header" ] || fail "$target/$slice does not declare required FFmpeg 9 major 63"
      verify_ffmpeg_maintenance "$target" "$headers" "$slice"
    elif [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
      found=0
      while IFS= read -r header; do
        if grep -Eq '^[[:space:]]*#define[[:space:]]+MPV_CLIENT_API_VERSION[[:space:]]+MPV_MAKE_VERSION\(2,[[:space:]]*6\)[[:space:]]*$' "$header"; then
          found=1
        fi
      done < <(find "$headers" -type f -name client.h | LC_ALL=C sort)
      [ "$found" = 1 ] || fail "Libmpv/$slice lacks the mpv 0.42.0 client API 2.6 header"
    fi

    # Inspect every architecture. A maintained patch series makes git describe append -dirty.
    if [ "$target" = Libavcodec-GPL ] ||
       { [ "$target" = Libmpv-GPL ] && [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; }; then
      arch_list="$(lipo -archs "$binary")"
      read -r -a arches <<<"$arch_list"
      for arch in "${arches[@]}"; do
        thin="$TMP/$target-$slice-$arch"
        if [ "${#arches[@]}" -eq 1 ]; then
          cp "$binary" "$thin"
        else
          lipo "$binary" -thin "$arch" -output "$thin"
        fi
        symbols="$("${NM[@]}" -gU "$thin" 2>/dev/null)" ||
          fail "cannot inspect defined symbols in $target/$slice [$arch]"
        if [ "$target" = Libavcodec-GPL ]; then
          grep -Eq '(^|[[:space:]])_?(ff_)?dovi_split(_bsf)?$' <<<"$symbols" ||
            fail "$target/$slice [$arch] lacks the defined dovi_split bitstream filter symbol"
        else
          grep -Eq '(^|[[:space:]])_?mpv_client_api_version$' <<<"$symbols" ||
            fail "$target/$slice [$arch] lacks the defined mpv client API symbol"
          strings_result="$(/usr/bin/strings "$thin")"
          grep -Eq '^mpv v0\.42\.0(-dirty)?$' <<<"$strings_result" ||
            fail "$target/$slice [$arch] mpv release marker differs"
        fi
      done
    fi
  done
done

if [ "$DEPENDENCY_PROFILE" != shipping ]; then
  # Dependency candidate identity is checked per slice and architecture. The RC header's
  # numeric 2200 value alone cannot establish stable status or source provenance.
  for dependency in Libplacebo lcms2; do
    for slice in "${SLICES[@]}"; do
      framework="$ARTIFACTS/$dependency.xcframework/$slice/$dependency.framework"
      binary="$framework/$dependency"
      headers="$framework/Headers"
      [ -f "$binary" ] && [ -d "$headers" ] || fail "missing $dependency candidate slice $slice"
      verify_arches "$binary" "$slice"
      if [ "$dependency" = Libplacebo ]; then
        version_pattern='^[[:space:]]*#define[[:space:]]+PL_API_VER[[:space:]]+387([[:space:]]|$)'
        header_name=config.h
        code_symbol=pl_renderer_reset
      else
        version_pattern='^[[:space:]]*#define[[:space:]]+LCMS_VERSION[[:space:]]+2200([[:space:]]|$)'
        header_name=lcms2.h
        code_symbol=cmsGetTagOffsetAndSize
      fi
      found=0
      while IFS= read -r header; do
        if grep -Eq "$version_pattern" "$header"; then
          if [ "$dependency" = lcms2 ]; then
            if [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
              grep -Fxq '// Version 2.20' "$header" || fail "LittleCMS stable release label differs in $slice"
            else
              grep -Fq 'Version 2.20rc1' "$header" || fail "LittleCMS prerelease label lost in $slice"
            fi
          fi
          found=1
        fi
      done < <(find "$headers" -type f -name "$header_name" | LC_ALL=C sort)
      [ "$found" = 1 ] || fail "$dependency candidate header version differs in $slice"
      read -r -a arches <<<"$(lipo -archs "$binary")"
      for arch in "${arches[@]}"; do
        thin="$TMP/$dependency-$slice-$arch"
        if [ "${#arches[@]}" -eq 1 ]; then cp "$binary" "$thin"
        else lipo "$binary" -thin "$arch" -output "$thin"; fi
        symbols="$("${NM[@]}" -gU "$thin" 2>/dev/null)" || fail "cannot inspect $dependency/$slice [$arch]"
        grep -Eq "(^|[[:space:]])_?${code_symbol}$" <<<"$symbols" ||
          fail "$dependency/$slice [$arch] lacks the selected dependency code symbol"
      done
    done
  done
fi

if [ "$DEPENDENCY_PROFILE" = native-upgrades-dav1d154-shaderc20261-hb150-v2 ] ||
   [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-v3 ] ||
   [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-crypto-v4 ] ||
   full_source_profile; then
  # dav1d's public API stays 7.0.0 across releases. Bind exact header bytes, actual
  # defined code, and the release-tag/commit descriptor in every thin archive.
  dav1d_version=1.5.4
  dav1d_pin=54706fc6bc0cdecab7e9593974a4039cc038fca7
  if [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
    dav1d_version=1.5.5
    dav1d_pin=6c7bee685677fd997a431302be4fea8ea4017606
  fi
  for slice in "${SLICES[@]}"; do
    framework="$ARTIFACTS/Libdav1d.xcframework/$slice/Libdav1d.framework"
    binary="$framework/Libdav1d"
    headers="$framework/Headers"
    [ -f "$binary" ] && [ -d "$headers" ] || fail "missing dav1d candidate slice $slice"
    verify_arches "$binary" "$slice"
    found=0
    while IFS= read -r header; do
      actual="$(shasum -a 256 "$header")"
      [ "${actual%% *}" = ee63fe5d8bba3a84ed9e57360ea593dbd81c7e9b731e2e02ca2724f813b89fdd ] && found=1
    done < <(find "$headers" -type f -name version.h | LC_ALL=C sort)
    [ "$found" = 1 ] || fail "dav1d $dav1d_version API header differs in $slice"
    read -r -a arches <<<"$(lipo -archs "$binary")"
    for arch in "${arches[@]}"; do
      thin="$TMP/Libdav1d-$slice-$arch"
      if [ "${#arches[@]}" -eq 1 ]; then cp "$binary" "$thin"
      else lipo "$binary" -thin "$arch" -output "$thin"; fi
      symbols="$("${NM[@]}" -gU "$thin" 2>/dev/null)" || fail "cannot inspect dav1d/$slice [$arch]"
      for code_symbol in dav1d_version dav1d_version_api dav1d_open; do
        grep -Eq "(^|[[:space:]])_?${code_symbol}$" <<<"$symbols" ||
          fail "dav1d/$slice [$arch] lacks $code_symbol"
      done
      found=0
      while IFS= read -r descriptor; do
        short="${descriptor#"$dav1d_version"-0-g}"
        if [[ "$descriptor" == "$dav1d_version"-0-g* && "$short" =~ ^[0-9a-f]{7,40}$ && "$dav1d_pin" == "$short"* ]]; then
          found=1
        fi
      done < <(/usr/bin/strings "$thin")
      [ "$found" = 1 ] || fail "dav1d/$slice [$arch] release/commit descriptor differs"
    done
  done
  # Revalidate both published archive identities and the fixed matrix receipt. The
  # original comparison ran once against trusted xcrun/lipo in the source builder.
  python3 "$REPO/scripts/native-media-hosted/evidence.py" apple-shaderc-receipt "$SHADERC_INPUTS"
fi

if [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-v3 ] ||
   [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-crypto-v4 ] ||
   full_source_profile; then
  openssl_patch=0
  openssl_release='OpenSSL 4.1.0 23 Oct 2026'
  openssl_profile=openssl-4.1.0-source-v1
  if [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
    openssl_patch=1
    openssl_release='OpenSSL 4.1.1 1 Dec 2026'
    openssl_profile=openssl-4.1.1-source-v1
  fi
  for dependency in Libcrypto Libssl; do
    for slice in "${SLICES[@]}"; do
      framework="$ARTIFACTS/$dependency.xcframework/$slice/$dependency.framework"
      binary="$framework/$dependency"
      headers="$framework/Headers"
      [ -f "$binary" ] && [ -d "$headers" ] || fail "missing $dependency source slice $slice"
      verify_arches "$binary" "$slice"
      found=0
      while IFS= read -r header; do
        if grep -Eq '^#[[:space:]]*define[[:space:]]+OPENSSL_VERSION_MAJOR[[:space:]]+4([[:space:]]|$)' "$header" &&
           grep -Eq '^#[[:space:]]*define[[:space:]]+OPENSSL_VERSION_MINOR[[:space:]]+1([[:space:]]|$)' "$header" &&
           grep -Eq "^#[[:space:]]*define[[:space:]]+OPENSSL_VERSION_PATCH[[:space:]]+$openssl_patch([[:space:]]|$)" "$header" &&
           grep -Fq "$openssl_release" "$header"; then found=1; fi
      done < <(find "$headers" -type f -name opensslv.h | LC_ALL=C sort)
      [ "$found" = 1 ] || fail "$dependency/$slice does not declare $openssl_release"
      read -r -a arches <<<"$(lipo -archs "$binary")"
      for arch in "${arches[@]}"; do
        thin="$TMP/$dependency-$slice-$arch"
        if [ "${#arches[@]}" -eq 1 ]; then cp "$binary" "$thin"
        else lipo "$binary" -thin "$arch" -output "$thin"; fi
        symbols="$("${NM[@]}" -gU "$thin" 2>/dev/null)" || fail "cannot inspect $dependency/$slice [$arch]"
        if [ "$dependency" = Libcrypto ]; then
          code_symbols=(OpenSSL_version OpenSSL_version_num)
          strings_result="$(/usr/bin/strings "$thin")"
          grep -Fxq "$openssl_release" <<<"$strings_result" || fail "libcrypto release string differs"
        else code_symbols=(SSL_new SSL_get1_peer_certificate); fi
        for code_symbol in "${code_symbols[@]}"; do
          grep -Eq "(^|[[:space:]])_?${code_symbol}$" <<<"$symbols" || fail "$dependency lacks $code_symbol"
        done
      done
    done
  done
  openssl_result="$(python3 "$REPO/scripts/native-media-hosted/evidence.py" apple-openssl-receipt "$OPENSSL_BUILDS")"
  grep -Fxq "PASS openssl-profile $openssl_profile" <<<"$openssl_result" || fail "OpenSSL receipt profile differs"
  printf '%s\n' "$openssl_result"
fi

if [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-crypto-v4 ] ||
   full_source_profile; then
  CRYPTO_SOURCE_HELPER="$CRYPTO_WORK/Sources/BuildScripts/crypto-release-sources.py"
  CRYPTO_GATE_HELPER="$CRYPTO_WORK/Sources/BuildScripts/crypto-chain-gate.py"
  CRYPTO_SOURCE_HELPER_SHA256="3c310499d446eed72eb16521b27c16f718f23e7ab1472dec1fad79cc40ed1537"
  CRYPTO_GATE_HELPER_SHA256="041dd13e48e1821f5d7bf049bb8eb097d3772d6ea867c15a3b7646779a3c015d"
  crypto_chain=native-upgrades-crypto-chain-v1
  if [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
    crypto_chain=native-upgrades-crypto-chain-v2
    CRYPTO_SOURCE_HELPER_SHA256="c2d16a1d6380e3bf0d2bf41acded9b4a22b2ae03bd9cff75f68a4d3c1396adba"
    CRYPTO_GATE_HELPER_SHA256="05c1861adfe66038f17589bc6cb593569d29f56daa80cccb10943987aaf6f0b4"
  fi
  [ -f "$CRYPTO_SOURCE_HELPER" ] && [ ! -L "$CRYPTO_SOURCE_HELPER" ] || fail "crypto source helper is missing"
  [ -f "$CRYPTO_GATE_HELPER" ] && [ ! -L "$CRYPTO_GATE_HELPER" ] || fail "crypto gate helper is missing"
  [ "$(shasum -a 256 "$CRYPTO_SOURCE_HELPER" | awk '{print $1}')" = "$CRYPTO_SOURCE_HELPER_SHA256" ] ||
    fail "crypto source helper hash is not the resealed parent pin"
  [ "$(shasum -a 256 "$CRYPTO_GATE_HELPER" | awk '{print $1}')" = "$CRYPTO_GATE_HELPER_SHA256" ] ||
    fail "crypto gate helper hash is not the resealed parent pin"
  # Re-read the authenticated release closure immediately before the content gate. The gate then
  # recomputes packaged/public-symbol correspondence and binds its own receipt to current bytes.
  python3 "$CRYPTO_SOURCE_HELPER" verify "$CRYPTO_WORK"
  python3 "$CRYPTO_GATE_HELPER" verify "$CRYPTO_WORK" "$PKG" \
    --dependency-profile "$crypto_chain"
fi

if full_source_profile; then
  SUBTITLE_SOURCE_HELPER="$CRYPTO_WORK/Sources/BuildScripts/subtitle-release-sources.py"
  SUBTITLE_SOURCE_HELPER_SHA256="d09496535e49241575093692846de60b9e5948819d6540c4002047d12b5d37f3"
  subtitle_profile=unibreak800-fribidi1017-harfbuzz1500-bluray150-freetype2150-release-sources-v4-pax-ns
  if [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
    SUBTITLE_SOURCE_HELPER_SHA256="ecf02d851bcfbdc464cd8bb27b419a654e6ee80a84465c7e0ddab2615d5fe348"
    subtitle_profile=unibreak801-fribidi1018-harfbuzz1520-bluray150-freetype2150-release-sources-v5-pax-ns
  fi
  SUBTITLE_CAPTURE="$CRYPTO_WORK/dist/subtitle-capture"
  SUBTITLE_BUILD_RECEIPT="$CRYPTO_WORK/dist/subtitle-builds/vortx-subtitle-builds.json"
  [ -f "$SUBTITLE_SOURCE_HELPER" ] && [ ! -L "$SUBTITLE_SOURCE_HELPER" ] ||
    fail "subtitle source helper is missing"
  [ "$(shasum -a 256 "$SUBTITLE_SOURCE_HELPER" | awk '{print $1}')" = "$SUBTITLE_SOURCE_HELPER_SHA256" ] ||
    fail "subtitle source helper hash is not the frozen packet pin"
  [ -d "$SUBTITLE_CAPTURE" ] && [ ! -L "$SUBTITLE_CAPTURE" ] ||
    fail "subtitle source capture is missing"
  [ -f "$SUBTITLE_BUILD_RECEIPT" ] && [ ! -L "$SUBTITLE_BUILD_RECEIPT" ] ||
    fail "subtitle build receipt is missing"
  # The strict producer receipt is the sole source-profile authority. It binds the exact selected
  # source profile and 36 build records to this WORK; no ambient caller variable can substitute a
  # different matrix.
  python3 "$SUBTITLE_SOURCE_HELPER" verify "$CRYPTO_WORK"
  python3 "$SUBTITLE_SOURCE_HELPER" verify-capture "$SUBTITLE_CAPTURE"
  subtitle_result="$(python3 "$REPO/scripts/native-media-hosted/evidence.py" apple-subtitle-receipt "$SUBTITLE_BUILD_RECEIPT")"
  grep -Fxq "PASS subtitle-profile $subtitle_profile" <<<"$subtitle_result" || fail "Subtitle receipt profile differs"
  printf '%s\n' "$subtitle_result"

  for dependency in Libunibreak Libfribidi Libharfbuzz Libbluray; do
    for slice in "${SLICES[@]}"; do
      framework="$ARTIFACTS/$dependency.xcframework/$slice/$dependency.framework"
      binary="$framework/$dependency"
      headers="$framework/Headers"
      [ -f "$binary" ] && [ -d "$headers" ] || fail "missing $dependency subtitle slice $slice"
      verify_arches "$binary" "$slice"
      case "$dependency" in
        Libunibreak)
          header_name=unibreakbase.h
          version_macros=(UNIBREAK_VERSION)
          symbol_patterns=(unibreak_version set_linebreaks_utf8 set_wordbreaks_utf8)
          ;;
        Libfribidi)
          header_name=fribidi-config.h
          version_macros=(FRIBIDI_MAJOR_VERSION FRIBIDI_MINOR_VERSION FRIBIDI_MICRO_VERSION)
          symbol_patterns=(fribidi_version_info)
          ;;
        Libharfbuzz)
          header_name=hb-version.h
          version_macros=(HB_VERSION_MAJOR HB_VERSION_MINOR HB_VERSION_MICRO)
          symbol_patterns=(hb_version_string)
          ;;
        Libbluray)
          header_name=bluray-version.h
          version_macros=(BLURAY_VERSION_MAJOR BLURAY_VERSION_MINOR BLURAY_VERSION_MICRO BLURAY_VERSION_STRING)
          symbol_patterns=(bd_get_version bd_open bd_close)
          ;;
      esac
      found=0
      while IFS= read -r header; do
        header_ok=1
        for version_macro in "${version_macros[@]}"; do
          grep -Eq "(^|[[:space:]])#define[[:space:]]+${version_macro}([[:space:]]|$)" "$header" || header_ok=0
        done
        if [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
          case "$dependency" in
            Libunibreak) versions=(0x0800) ;; # 8.0.1 retains the 8.0 API number.
            Libfribidi) versions=(1 0 18) ;;
            Libharfbuzz) versions=(15 2 0) ;;
            Libbluray) versions=() ;; # The exact stable definitions are checked below.
          esac
          for index in "${!versions[@]}"; do
            version_macro_matches "$header" "${version_macros[$index]}" "${versions[$index]}" || header_ok=0
          done
        fi
        if [ "$dependency" = Libbluray ]; then
          for macro_value in BLURAY_VERSION_MAJOR:1 BLURAY_VERSION_MINOR:5 BLURAY_VERSION_MICRO:0; do
            macro="${macro_value%%:*}"
            value="${macro_value#*:}"
            [ "$(grep -Ec "^[[:space:]]*#define[[:space:]]+$macro[[:space:]]+$value[[:space:]]*$" "$header")" = 1 ] || header_ok=0
            [ "$(grep -Ec "^[[:space:]]*#define[[:space:]]+$macro([[:space:]]|$)" "$header")" = 1 ] || header_ok=0
          done
          [ "$(grep -Ec '^[[:space:]]*#define[[:space:]]+BLURAY_VERSION_STRING[[:space:]]+"1\.5\.0"[[:space:]]*$' "$header")" = 1 ] || header_ok=0
          [ "$(grep -Ec '^[[:space:]]*#define[[:space:]]+BLURAY_VERSION_STRING([[:space:]]|$)' "$header")" = 1 ] || header_ok=0
        fi
        [ "$header_ok" = 1 ] && found=1
      done < <(find "$headers" -type f -name "$header_name" | LC_ALL=C sort)
      [ "$found" = 1 ] || fail "$dependency/$slice lacks the retained official version macros"
      read -r -a arches <<<"$(lipo -archs "$binary")"
      for arch in "${arches[@]}"; do
        thin="$TMP/$dependency-$slice-$arch"
        if [ "${#arches[@]}" -eq 1 ]; then cp "$binary" "$thin"
        else lipo "$binary" -thin "$arch" -output "$thin"; fi
        symbols="$("${NM[@]}" -gU "$thin" 2>/dev/null)" || fail "cannot inspect $dependency/$slice [$arch]"
        for symbol in "${symbol_patterns[@]}"; do
          grep -Eq "(^|[[:space:]])_?$symbol$" <<<"$symbols" ||
            fail "$dependency/$slice [$arch] lacks selected public version/data symbol $symbol"
        done
        if [ "$dependency" = Libbluray ]; then
          # Embedded UDF uses hidden visibility; require defined code, not export visibility.
          embedded_symbols="$("${NM[@]}" -U "$thin" 2>/dev/null)" || fail "cannot inspect bundled UDF/$slice [$arch]"
          for symbol in udfread_open udfread_close; do
            grep -Eq "[[:space:]][Tt][[:space:]]+_?$symbol$" <<<"$embedded_symbols" ||
              fail "Libbluray/$slice [$arch] lacks embedded UDF code $symbol"
          done
        fi
      done
    done
  done
fi

# The existing TLS gate checks every Libavformat architecture, config macros, SecureTransport
# imports, and absence of GnuTLS references. Keep it in this content gate so release fetches cannot
# stop after a checksum/unzip or accidentally skip the security backend proof.
"$REPO/scripts/verify-mpvkit-dvfel-apple-tls.sh" "$PKG"

if full_source_profile; then
  for slice in "${SLICES[@]}"; do
    framework="$ARTIFACTS/Libfreetype.xcframework/$slice/Libfreetype.framework"
    binary="$framework/Libfreetype"
    header="$framework/Headers/freetype2/freetype/freetype.h"
    [ -f "$binary" ] && [ -f "$header" ] || fail "missing source-built FreeType slice $slice"
    verify_arches "$binary" "$slice"
    for macro_value in FREETYPE_MAJOR:2 FREETYPE_MINOR:15 FREETYPE_PATCH:0; do
      macro="${macro_value%:*}"; value="${macro_value#*:}"
      grep -Eq "^[[:space:]]*#define[[:space:]]+$macro[[:space:]]+$value([[:space:]]|$)" "$header" || fail "FreeType header release differs"
    done
    read -r -a arches <<<"$(lipo -archs "$binary")"
    for arch in "${arches[@]}"; do
      thin="$TMP/FreeType-$slice-$arch"
      if [ "${#arches[@]}" -eq 1 ]; then cp "$binary" "$thin"; else lipo "$binary" -thin "$arch" -output "$thin"; fi
      symbols="$("${NM[@]}" -gU "$thin" 2>/dev/null)" || fail "cannot inspect source-built FreeType"
      for code_symbol in FT_Init_FreeType FT_New_Memory_Face FT_Load_Glyph FT_Render_Glyph FT_Library_Version; do
        grep -Eq "(^|[[:space:]])_?${code_symbol}$" <<<"$symbols" || fail "FreeType public API symbol absent: $code_symbol"
      done
    done
  done
fi

if full_source_profile; then
  python3 "$REPO/scripts/native-media-hosted/evidence.py" apple-dovi-receipt "$CRYPTO_WORK/dist/dovi-builds/vortx-dovi-builds.json"
fi
if [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
  echo "MPVKit-DVFEL ARTIFACT VERIFY PASSED: FFmpeg 9.1 (libavcodec 63.24.100, libavformat 63.16.100), mpv 0.42.0, dovi_split, and Apple TLS gates"
else
  echo "MPVKit-DVFEL ARTIFACT VERIFY PASSED: FFmpeg 9.0.2 (libavcodec/libavformat 63.1.102), dovi_split, and Apple TLS gates"
fi

if [ "$DEPENDENCY_PROFILE" = libplacebo-7.387.0-lcms2.20rc1-source-v1 ]; then
  echo "PASS dependency-profile libplacebo-7.387.0-lcms2.20rc1-source-v1"
elif [ "$DEPENDENCY_PROFILE" = native-upgrades-dav1d154-shaderc20261-hb150-v2 ]; then
  echo "PASS dependency-profile native-upgrades-dav1d154-shaderc20261-hb150-v2"
elif [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-v3 ]; then
  echo "PASS openssl-profile openssl-4.1.0-source-v1"
  echo "PASS dependency-profile native-upgrades-openssl410-v3"
elif [ "$DEPENDENCY_PROFILE" = native-upgrades-openssl410-crypto-v4 ]; then
  echo "PASS openssl-profile openssl-4.1.0-source-v1"
  echo "PASS crypto-profile gmp-6.3.0-nettle-4.0-gnutls-3.8.13-samba-4.15.13-2512-source-v1"
  echo "PASS dependency-profile native-upgrades-openssl410-crypto-v4"
elif [ "$DEPENDENCY_PROFILE" = "$V8_PROFILE" ]; then
  echo "PASS openssl-profile openssl-4.1.1-source-v1"
  echo "PASS crypto-profile gmp-6.3.0-nettle-4.0-gnutls-3.8.14-samba-4.15.13-2512-source-v2"
  echo "PASS subtitle-profile unibreak801-fribidi1018-harfbuzz1520-bluray150-freetype2150-release-sources-v5-pax-ns"
  echo "PASS dependency-profile native-upgrades-openssl411-crypto-subtitles-bluray150-freetype2150-libdovi340-mpv042-ffmpeg91-v8"
fi
