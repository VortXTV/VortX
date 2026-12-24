#!/bin/bash
# Rebuild app/Vendor/MPVKit-DVFEL from pinned upstream sources.
#
# WHY WE OWN THIS BUILD
# ---------------------
# Dolby Vision Profile 7 carries a base layer (BL) plus an enhancement layer (EL). Until now we
# decoded the BL and threw the EL away, so P7 titles played as a tone-mapped base layer and, worse,
# got NO Dolby Vision metadata at all on the libmpv lane. mpv master added BL+EL pairing and
# libplacebo master added the renderer-side FEL composite that consumes it.
#
# libplacebo now has a stable FEL release; it remains coupled to the custom mpv base:
# every line of mpv's FEL code sits behind
# `#if PL_API_VER >= 367`, and the extra gate at video/mp_image.c:1191 (`#elif PL_API_VER < 370`)
# is what stops P7 FEL streams being filtered out of DV metadata mapping entirely. Upstream MPVKit
# links a PREBUILT libplacebo 7.360.1 = PL_API_VER 360, so bumping only mpv would compile the whole
# feature out SILENTLY with a green build, while still paying for a second decoder whose output is
# discarded. That is why libplacebo must be built FROM SOURCE at >= 370 and why this script exists.
#
# WHAT IS PINNED (exact SHAs, never a moving master, so builds are reproducible)
#   mpv        b0841e8c4d156b8403dc1876c4cbd9011eb583f3  v0.42.0
#   libplacebo 275f7dea27924cdd34ab2e6c20e448b6bc4fab65  v7.387.0 stable, PL_API_VER 387
#   LittleCMS  7717fce0d85447ef3b2df0cca2e99207c15eeecd  lcms2.20 stable source candidate
#   dav1d      6c7bee685677fd997a431302be4fea8ea4017606  1.5.5 source candidate
#   Shaderc    2026.1.0 wrapper; paired published all-ZIP/XCFramework identities checked
#   OpenSSL    e6d19b7ea82019f3b12f1dc6c291e4d7bda36e39 4.1.1 latest-stable source candidate
#   FFmpeg     74e4393595cf2b5857f0da925c4e0dd74ea306e5  n9.1 release
#
# FFmpeg MOVED, and this paragraph is the record of why and of what it cost. The pin was n8.1.2
# (libavcodec 62.28.102, libavformat 62.12.102). At that version the `dovi_split` bitstream filter
# does not exist at all: a symbol count on our own shipped ios-arm64 Libavcodec returned 0 for
# `dovi_split` against 33 for `dovi_rpu`. mpv's Profile 7 splitter therefore always got NULL back
# and logged "rendering base layer only", so single-track NALU-interleaved Dolby Vision Profile 7
# rendered as base layer only. That is the whole reason for the move. release/9.0 carries
# 6026988b75 (the BSF itself) and 5f6dff5e7d (hvcE -> AV_PKT_DATA_HEVC_CONF, which feeds the split
# enhancement layer its extradata), and lands libavcodec/libavformat on 63.1.100, which also clears
# mpv's `LIBAVFORMAT_VERSION_INT >= AV_VERSION_INT(62, 19, 100)` gate on lavf-side dual-track DV
# pairing (MP4/MOV/HLS/DASH; native MKV never needed it).
#
# release/8.1 was not an option: release branches bump micro only, so its tip is still 62.28.102 and
# waiting there delivers those commits never. Cherry-picking was not an option either: raising
# libavcodec past 62.30.100 switches on mpv's demux/packet.c App5 path whose FFmpeg API does not
# exist at n8.1.2, so mpv stops compiling. master was unnecessary.
#
# Before the move, this file recorded a direct-Swift-API risk. A source audit refuted it: the 67
# distinct FFmpeg functions VortX calls had zero removals or signature changes through master, and
# libavutil/dovi_meta.h was byte-identical, so the synthetic DV record was unaffected. The remaining
# unmeasured cost was MPVKit patch rebasing; the measured result below closed that gate.
#
# Apple TLS is pinned deliberately too. FFmpeg must select SecureTransport and explicitly disable
# GnuTLS. The GnuTLS artifact stays available to libsmbclient, but its system-trust loader is
# unavailable on tvOS. FFmpeg 9 enables peer verification, so selecting that backend leaves HTTPS
# with no trust anchors and every open fails with EIO. SecureTransport uses the Apple trust store
# while retaining certificate and hostname verification.
#
# FFmpeg 9.1 and mpv 0.42.0 each use the release tag and its exact commit.
# The versioned directories separate these builds from the earlier 9.0 caches.
#
# WHAT THE ORIGINAL REBASE COST. Upstream MPVKit shipped no FFmpeg patches, so that version
# move initially needed only configure changes. Our later response-witness patch is separate,
# based on the exact n9.1 http.c, and does not activate a remote subtitle reader.
# Exactly one original configure option died: `--enable-libshaderc`, removed upstream
# by 062de19095 "configure: remove libshaderc and libglslang support", which release/9.0 contains.
# The flag appears 7 times in n8.1.2's configure and 0 times in release/9.0's, and FFmpeg's configure
# dies on unknown options, so `.libshaderc` had to come out of the dependencyLibrary array in
# main.swift. A dry configure run of the full 224-flag option set against release/9.0 otherwise
# succeeded, with `--enable-decoder=sonic` warning ("did not match anything") and not dying. shaderc
# itself is still built and still shipped; only FFmpeg stopped linking it.
#
# Our delta to MPVKit is kept in separate reviewable patches:
#   scripts/mpvkit-dvfel.patch        patches MPVKit's Package.swift and build driver: dependency
#                                     pins, libplacebo source build, Security.framework linkage,
#                                     Apple TLS selection, and the E-AC-3 encoder.
#                                     Also carries exact 0002 frontend WMO for one Swift object.
#                                     base.swift keeps pkg-config metadata within each target.
#   scripts/mpv-moltenvk-resize.patch patches MPV itself. Installed below as patch 0004 next to
#                                     MPVKit's own 0001-0003, because it edits the file MPVKit's 0001
#                                     creates and so must be applied after it.
#   scripts/mpv-coreaudio-hotplug-lifecycle.patch patches MPV's native CoreAudio init-failure
#                                     cleanup. Installed as 0005; no mpv version/audio policy bump.
#   scripts/mpv-http-seek-interrupt.patch interrupts obsolete HTTP I/O for an accepted seek
#                                     and reopens only that source at its exact byte offset (0006).
#   scripts/mpv-avfoundation-feed-backoff.patch backs off MPV's AVFoundation audio feed while mpv
#                                     has no samples instead of re-entering it at once (0020).
# LittleCMS is also built from exact official RC source and assembled as a local target.
# Every other unlisted library retains the MPVKit 1.0.0 wrapper pin.
#
# Cost: a full clean run builds 9 slices (ios, isimulator x2, tvos x2, tvsimulator x2, macos x2)
# of FFmpeg, libplacebo and mpv from source. Budget hours, not minutes, and ~20 GB of scratch.
set -euo pipefail

# Fixture-only source/ref/patch overrides are accepted only in preflight mode; ordinary builds
# retain the pinned source and patch below. The explicit worktree and destination overrides remain
# available to the release/build orchestration after its compatibility gates.
PREFLIGHT_ONLY="${MPVKIT_DVFEL_PREFLIGHT_ONLY:-0}"
MPVKIT_REF="2103893078c5e339073b11737b86f7f22b9c4491"   # MPVKit 1.0.0 tip, the base for our patch
if [ "$PREFLIGHT_ONLY" = "1" ] && [ -n "${MPVKIT_DVFEL_REF:-}" ]; then
  MPVKIT_REF="$MPVKIT_DVFEL_REF"
fi
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
# The canonical source checkout is deliberately a sibling of VortX, so the build does not silently
# fall back to a second HOME cache that can retain a different MPVKit history. MPVKIT_DVFEL_WORK is
# an explicit override for an isolated checkout (it names the checkout itself, not its parent).
MPVKIT_DIR="${MPVKIT_DVFEL_WORK:-$REPO/../MPVKit}"
# Keep the short name for the focused archive-gate fixture and older local wrappers; it aliases the
# exact checkout above rather than reintroducing a second cache root.
WORK="$MPVKIT_DIR"
MPVKIT_SOURCE_URL="https://github.com/mpvkit/MPVKit.git"
if [ "$PREFLIGHT_ONLY" = "1" ] && [ -n "${MPVKIT_DVFEL_SOURCE_URL:-}" ]; then
  MPVKIT_SOURCE_URL="$MPVKIT_DVFEL_SOURCE_URL"
fi
# Keep the rebuilt package in the canonical stage directory until the application compatibility
# build accepts it. Callers may provide an explicit destination after that gate has passed.
DEST="${MPVKIT_DVFEL_DEST:-$REPO/_build/MPVKit-DVFEL}"
DEST_ROOT="$(dirname "$DEST")"
PATCH="$REPO/scripts/mpvkit-dvfel.patch"
if [ "$PREFLIGHT_ONLY" = "1" ] && [ -n "${MPVKIT_DVFEL_PATCH:-}" ]; then
  PATCH="$MPVKIT_DVFEL_PATCH"
fi

fail() {
  echo "build-mpvkit-dvfel: $*" >&2
  exit 1
}

# The authenticated release trees are build inputs. HarfBuzz's GPU-header helper
# already handles a denied source copy by comparing it with the generated output.
# Keep source modes/timestamps and the strict before/after verifier unchanged.
run_with_subtitle_sources_readonly() (
  set -euo pipefail
  [ "$#" -ge 2 ] || { echo 'subtitle readonly: work and absolute command required' >&2; exit 1; }
  subtitle_work="$1"
  shift
  [ -d "$subtitle_work" ] && [ ! -L "$subtitle_work" ] &&
    [ "$(cd "$subtitle_work" && pwd -P)" = "$subtitle_work" ] || exit 1
  case "$1" in /*) ;; *) echo 'subtitle readonly: absolute executable required' >&2; exit 1 ;; esac
  [ -f "$1" ] && [ -x "$1" ] || exit 1
  for subtitle_source in \
    "$subtitle_work/dist/libunibreak-8.0.1-ac0dcc96" \
    "$subtitle_work/dist/libfribidi-1.0.18-1de5e807" \
    "$subtitle_work/dist/libharfbuzz-15.2.0-e2ec4909" \
    "$subtitle_work/dist/libbluray-1.5.0-f676408e" \
    "$subtitle_work/dist/libfreetype-2.15.0-37515cf5"; do
    [ -d "$subtitle_source" ] && [ ! -L "$subtitle_source" ] &&
      [ "$(cd "$subtitle_source" && pwd -P)" = "$subtitle_source" ] || exit 1
  done
  subtitle_policy='(version 1)
(allow default)
(deny file-write*
  (subpath (param "SRC_UNIBREAK"))
  (subpath (param "SRC_FRIBIDI"))
  (subpath (param "SRC_HARFBUZZ"))
  (subpath (param "SRC_BLURAY"))
  (subpath (param "SRC_FREETYPE")))'
  PYTHONDONTWRITEBYTECODE=1 /usr/bin/sandbox-exec \
    -D "SRC_UNIBREAK=$subtitle_work/dist/libunibreak-8.0.1-ac0dcc96" \
    -D "SRC_FRIBIDI=$subtitle_work/dist/libfribidi-1.0.18-1de5e807" \
    -D "SRC_HARFBUZZ=$subtitle_work/dist/libharfbuzz-15.2.0-e2ec4909" \
    -D "SRC_BLURAY=$subtitle_work/dist/libbluray-1.5.0-f676408e" \
    -D "SRC_FREETYPE=$subtitle_work/dist/libfreetype-2.15.0-37515cf5" \
    -p "$subtitle_policy" "$@"
)

mkdir -p "$DEST_ROOT"

matches_exact_patch_tree() {
  local patch_path="$1"
  local temporary path
  temporary="$(mktemp -d "$DEST_ROOT/mpvkit-state.XXXXXX")"

  if ! (cd "$MPVKIT_DIR" && git archive HEAD | tar -x -C "$temporary"); then
    rm -rf "$temporary"
    return 1
  fi
  if ! (cd "$MPVKIT_DIR" && git apply --unsafe-paths --directory="$temporary" "$patch_path"); then
    rm -rf "$temporary"
    return 1
  fi
  while IFS= read -r path; do
    if [ ! -f "$temporary/$path" ] && [ ! -L "$temporary/$path" ]; then
      rm -rf "$temporary"
      return 1
    fi
    if ! cmp -s "$temporary/$path" "$MPVKIT_DIR/$path"; then
      rm -rf "$temporary"
      return 1
    fi
  done < <(git -C "$MPVKIT_DIR" ls-tree -r --name-only HEAD)

  # The native source helpers are deliberately untracked carrier files. If one appears in the
  # candidate checkout, the exact approved patch must also create a regular, byte-identical file
  # in the temporary patched tree. This closes the dirty-check gap without admitting arbitrary
  # untracked files or JSON receipts.
  for helper in Sources/BuildScripts/crypto-release-sources.py Sources/BuildScripts/crypto-chain-gate.py Sources/BuildScripts/subtitle-release-sources.py Sources/BuildScripts/dovi-source-build.py Sources/BuildScripts/dovi-source-map.json Sources/BuildScripts/dovi-source-policy.json; do
    if [ -e "$MPVKIT_DIR/$helper" ] || [ -e "$temporary/$helper" ]; then
      if [ ! -f "$MPVKIT_DIR/$helper" ] || [ -L "$MPVKIT_DIR/$helper" ] ||
         [ ! -f "$temporary/$helper" ] || [ -L "$temporary/$helper" ] ||
         ! cmp -s "$MPVKIT_DIR/$helper" "$temporary/$helper"; then
        rm -rf "$temporary"
        return 1
      fi
    fi
  done

  rm -rf "$temporary"
  return 0
}

for tool in meson ninja cmake pkg-config nasm wget curl; do
  command -v "$tool" >/dev/null || { echo "missing build tool: $tool (brew install $tool)" >&2; exit 1; }
done

# The combined candidate consumes only these fixed release bodies. The download directory is
# deliberately fresh and outside every Git source root; no caller-supplied URL, archive, hash or
# cache is accepted. This function is inert in preflight mode and runs only after the exact MPVKit
# source/patch admission above has succeeded.
prepare_crypto_sources() {
  local helper="$MPVKIT_DIR/Sources/BuildScripts/crypto-release-sources.py"
  local stage="$WORK/dist/crypto-source-download-v2"
  [ -f "$helper" ] && [ ! -L "$helper" ] || fail "crypto source helper is missing or linked"
  [ ! -e "$stage" ] && [ ! -L "$stage" ] || fail "crypto source staging directory must be fresh"
  mkdir -p "$stage"
  local python_bin="$(command -v python3)"
  [ -x "$python_bin" ] || fail "supported python3 executable is required"
  "$python_bin" - <<'PY'
import sys
import zipfile
if sys.version_info < (3, 10):
    raise SystemExit("Python 3.10 or newer is required for strict archive handling")
if not hasattr(zipfile, "ZipFile"):
    raise SystemExit("strict archive reader is unavailable")
PY
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location --retry 3 --max-time 600 --max-filesize 8388608 --output "$stage/gmp-6.3.0.tar.xz" \
    https://ftp.gnu.org/gnu/gmp/gmp-6.3.0.tar.xz
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location --retry 3 --max-time 600 --max-filesize 8388608 --output "$stage/nettle-4.0.tar.gz" \
    https://ftp.gnu.org/gnu/nettle/nettle-4.0.tar.gz
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location --retry 3 --max-time 600 --max-filesize 8388608 --output "$stage/gnutls-3.8.14.tar.xz" \
    https://www.gnupg.org/ftp/gcrypt/gnutls/v3.8/gnutls-3.8.14.tar.xz
  [ "$(wc -c <"$stage/gmp-6.3.0.tar.xz" | tr -d ' ')" = 2094196 ] || fail "GMP release size differs"
  [ "$(wc -c <"$stage/gnutls-3.8.14.tar.xz" | tr -d ' ')" = 7375044 ] || fail "GnuTLS release size differs"
  [ "$(wc -c <"$stage/nettle-4.0.tar.gz" | tr -d ' ')" -le 8388608 ] || fail "Nettle release exceeds bound"
  printf '%s  %s\n' \
    a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898 "$stage/gmp-6.3.0.tar.xz" \
    3addbc00da01846b232fb3bc453538ea5468da43033f21bb345cb1e9073f5094 "$stage/nettle-4.0.tar.gz" \
    7e2d258071f5db9620aa7ff34259331d004f7beafa3eb18560cfaf60acfbf02a "$stage/gnutls-3.8.14.tar.xz" | shasum -a 256 -c - ||
    fail "crypto release body digest differs"
  "$python_bin" "$helper" prepare "$WORK" "$stage"
  "$python_bin" "$helper" verify "$WORK"
}

# The subtitle candidate consumes only these fixed release bodies. The download directory is
# deliberately fresh and outside every Git source root; no caller-supplied URL, archive, hash or
# cache is accepted. This function runs before SwiftPM so source selectors and receipts cannot
# drift after the native build begins.
prepare_subtitle_sources() {
  local helper="$MPVKIT_DIR/Sources/BuildScripts/subtitle-release-sources.py"
  [ -f "$helper" ] && [ ! -L "$helper" ] || fail "subtitle source helper is missing or linked"
  local python_bin="$(command -v python3)"
  [ -x "$python_bin" ] || fail "supported python3 executable is required"
  "$python_bin" - <<'PY'
import sys
import zipfile
if sys.version_info < (3, 10):
    raise SystemExit("Python 3.10 or newer is required for strict archive handling")
if not hasattr(zipfile, "ZipFile"):
    raise SystemExit("strict archive reader is unavailable")
PY
  if [ -e "$WORK/dist/subtitle-sources-v5" ] || [ -L "$WORK/dist/subtitle-sources-v5" ]; then
    "$python_bin" "$helper" verify-freetype "$WORK"
    return
  fi
  # Older receipts retain their own profiles. A new source family needs fresh roots.
  local stage="$WORK/dist/subtitle-source-download-v5"
  [ ! -e "$stage" ] && [ ! -L "$stage" ] || fail "subtitle source staging directory must be fresh"
  mkdir -p "$stage"
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location --retry 3 --max-time 600 --max-filesize 8388608 --output "$stage/libbluray-1.5.0.tar.xz" \
    https://download.videolan.org/pub/videolan/libbluray/1.5.0/libbluray-1.5.0.tar.xz
  [ "$(wc -c <"$stage/libbluray-1.5.0.tar.xz" | tr -d ' ')" = 473072 ] || fail "libbluray release size differs"
  printf '%s  %s\n' \
    f676408e91a5d321abf8b8d4dfdae36205c297dab5c54c3ec519639025f474a2 "$stage/libbluray-1.5.0.tar.xz" | shasum -a 256 -c - ||
    fail "libbluray release body digest differs"
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location --retry 3 --max-time 600 --max-filesize 8388608 --output "$stage/libunibreak-8.0.1.tar.gz" \
    https://github.com/adah1972/libunibreak/releases/download/libunibreak_8_0_1/libunibreak-8.0.1.tar.gz
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location --retry 3 --max-time 600 --max-filesize 8388608 --output "$stage/fribidi-1.0.18.tar.xz" \
    https://github.com/fribidi/fribidi/releases/download/v1.0.18/fribidi-1.0.18.tar.xz
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --location --retry 3 --max-time 600 --max-filesize 33554432 --output "$stage/harfbuzz-15.2.0.tar.xz" \
    https://github.com/harfbuzz/harfbuzz/releases/download/15.2.0/harfbuzz-15.2.0.tar.xz
  [ "$(wc -c <"$stage/libunibreak-8.0.1.tar.gz" | tr -d ' ')" = 1110719 ] || fail "libunibreak release size differs"
  [ "$(wc -c <"$stage/fribidi-1.0.18.tar.xz" | tr -d ' ')" = 1222656 ] || fail "FriBidi release size differs"
  [ "$(wc -c <"$stage/harfbuzz-15.2.0.tar.xz" | tr -d ' ')" = 20761992 ] || fail "HarfBuzz release size differs"
  printf '%s  %s\n' \
    ac0dcc96c395bc86ff7f86f6b91d8b45bc8c39db775f3f1e73f947a11520737b "$stage/libunibreak-8.0.1.tar.gz" \
    1de5e8073d035388b71d0b2d452b1da1f8caeea8a7702997b401fe1b6250727f "$stage/fribidi-1.0.18.tar.xz" \
    e2ec49090744383cdbe7df808c1cedaafba06a97be8dc4211fe546ba585f12cb "$stage/harfbuzz-15.2.0.tar.xz" | shasum -a 256 -c - ||
    fail "subtitle release body digest differs"
  # Fixed immutable official source GET; redirects are not followed. Source
  # preparation authenticates every Git body/mode before publishing a tree.
  curl --proto '=https' --tlsv1.2 --fail --max-time 600 --max-filesize 2594500 \
    --output "$stage/freetype-37515cf56ba3349656049edbed89ffc6f6466f2d.tar.gz" \
    'https://gitlab.freedesktop.org/freetype/freetype/-/archive/37515cf56ba3349656049edbed89ffc6f6466f2d/freetype-37515cf56ba3349656049edbed89ffc6f6466f2d.tar.gz'
  [ "$(wc -c <"$stage/freetype-37515cf56ba3349656049edbed89ffc6f6466f2d.tar.gz" | tr -d ' ')" = 2594500 ] || fail "FreeType raw source size differs"
  printf '%s  %s\n' 9efee8b0508e142f38d1c7e2e192d3e5041aa4bbf6c2ab1a901518211f76a914 "$stage/freetype-37515cf56ba3349656049edbed89ffc6f6466f2d.tar.gz" | shasum -a 256 -c - || fail "FreeType raw source SHA256 differs"
  "$python_bin" "$helper" prepare "$WORK" "$stage"
  "$python_bin" "$helper" verify-freetype "$WORK"
}

if [ ! -e "$MPVKIT_DIR" ]; then
  mkdir -p "$(dirname "$MPVKIT_DIR")"
  git clone --no-checkout "$MPVKIT_SOURCE_URL" "$MPVKIT_DIR" ||
    fail "fresh MPVKit clone failed: $MPVKIT_DIR"
  git -C "$MPVKIT_DIR" fetch --quiet --depth 1 origin "$MPVKIT_REF" ||
    fail "fresh MPVKit clone does not contain pinned commit $MPVKIT_REF"
  git -C "$MPVKIT_DIR" checkout --quiet --detach "$MPVKIT_REF" ||
    fail "fresh MPVKit checkout failed for pinned commit $MPVKIT_REF"
  FRESH_HEAD="$(git -C "$MPVKIT_DIR" rev-parse HEAD)" || fail "cannot read fresh MPVKit HEAD"
  [ "$FRESH_HEAD" = "$MPVKIT_REF" ] ||
    fail "fresh MPVKit HEAD mismatch: expected $MPVKIT_REF, got $FRESH_HEAD"
elif [ ! -e "$MPVKIT_DIR/.git" ]; then
  fail "MPVKit path exists but is not a Git checkout: $MPVKIT_DIR"
else
  CURRENT_HEAD="$(git -C "$MPVKIT_DIR" rev-parse HEAD 2>/dev/null)" ||
    fail "cannot read existing MPVKit HEAD: $MPVKIT_DIR"
  [ "$CURRENT_HEAD" = "$MPVKIT_REF" ] ||
    fail "existing MPVKit checkout is on $CURRENT_HEAD, expected pinned $MPVKIT_REF; refusing to switch it"
  if ! git -C "$MPVKIT_DIR" diff --cached --quiet; then
    fail "existing MPVKit checkout has staged changes; refusing to reuse it"
  fi
  STATUS="$(git -C "$MPVKIT_DIR" status --porcelain --untracked-files=all)"
  if [ -n "$STATUS" ] && ! matches_exact_patch_tree "$PATCH"; then
    fail "existing MPVKit checkout differs from the exact approved VortX patch; refusing arbitrary or partial dirty state"
  fi
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    case "$line" in
      '?? Sources/BuildScripts/patch/FFmpeg/0005-finite-reference-reader.patch'|'?? Sources/BuildScripts/patch/FFmpeg/0006-http-completeness.patch'|'?? Sources/BuildScripts/patch/libmpv/0019-finite-reference-reader.patch'|'?? Sources/BuildScripts/patch/libmpv/0020-avfoundation-feed-backoff.patch') ;;
      '?? Sources/BuildScripts/crypto-release-sources.py'|'?? Sources/BuildScripts/crypto-chain-gate.py'|'?? Sources/BuildScripts/subtitle-release-sources.py'|'?? Sources/BuildScripts/dovi-source-build.py'|'?? Sources/BuildScripts/dovi-source-map.json'|'?? Sources/BuildScripts/dovi-source-policy.json')
        helper_path="${line#?? }"
        [ -f "$MPVKIT_DIR/$helper_path" ] && [ ! -L "$MPVKIT_DIR/$helper_path" ] ||
          fail "native source helper must be a regular file: $MPVKIT_DIR/$helper_path" ;;
      ' M Package.swift'|'M Package.swift'|' M Sources/BuildScripts/XCFrameworkBuild/main.swift'|'M Sources/BuildScripts/XCFrameworkBuild/main.swift'|' M Sources/BuildScripts/XCFrameworkBuild/base.swift'|'M Sources/BuildScripts/XCFrameworkBuild/base.swift'|' M Sources/BuildScripts/patch/libmpv/0002-revert-build-static.patch'|'M Sources/BuildScripts/patch/libmpv/0002-revert-build-static.patch') ;;
      '?? .build/'*|'?? dist/'*|'?? Sources/BuildScripts/patch/libmpv/0004-moltenvk-context-check-events-resize.patch'|'?? Sources/BuildScripts/patch/libmpv/0005-coreaudio-hotplug-lifecycle.patch'|'?? Sources/BuildScripts/patch/libmpv/0006-http-seek-interrupt.patch'|'?? Sources/BuildScripts/patch/libmpv/0009-original-local-file-witness.patch'|'?? Sources/BuildScripts/patch/libmpv/0011-owned-subtitle-constructor.patch'|'?? Sources/BuildScripts/patch/libmpv/0012-owned-subtitle-publication.patch'|'?? Sources/BuildScripts/patch/libmpv/0013-original-http-reference-recipe.patch'|'?? Sources/BuildScripts/patch/libmpv/0014-original-http-cancel-lifetime.patch'|'?? Sources/BuildScripts/patch/FFmpeg/0001-response-witness.patch'|'?? Sources/BuildScripts/patch/FFmpeg/0002-response-generation.patch'|'?? Sources/BuildScripts/patch/libmpv/0015-completed-response-observation.patch'|'?? Sources/BuildScripts/patch/FFmpeg/0003-sent-request-evidence.patch'|'?? Sources/BuildScripts/patch/libmpv/0016-sent-request-evidence.patch'|'?? Sources/BuildScripts/patch/libmpv/0017-bounded-prefix-request.patch'|'?? Sources/BuildScripts/patch/FFmpeg/0004-original-transport-evidence.patch'|'?? Sources/BuildScripts/patch/libmpv/0018-original-transport-evidence.patch') ;;
      *) fail "existing MPVKit checkout has unexpected dirty state: $line" ;;
    esac
  done <<< "$STATUS"
fi

# Fixed helpers require physical paths; the maintained sibling default contains
# /../ until checkout creation/identity validation has completed above.
MPVKIT_DIR="$(cd "$MPVKIT_DIR" && pwd -P)" || fail "cannot resolve validated MPVKit work directory"
WORK="$MPVKIT_DIR"
cd "$MPVKIT_DIR"
if git apply --check "$PATCH" >/dev/null 2>&1; then
  git apply "$PATCH"
elif git apply --reverse --check "$PATCH" >/dev/null 2>&1; then
  echo "build-mpvkit-dvfel: exact MPVKit patch already applied; reusing it"
else
  fail "MPVKit patch neither applies cleanly nor matches the already-applied exact patch; inspect $MPVKIT_DIR"
fi

# Future producer metadata only; keep the exact canonical patch and retry copy bound.
RESPONSE_PATCH="$REPO/scripts/ffmpeg-response-witness.patch"
RESPONSE_PATCH_HASH="$(shasum -a 256 "$RESPONSE_PATCH")"
[ "${RESPONSE_PATCH_HASH%% *}" = "c92c5107957c9c57eb1f665e294c76026803a4860ff96c6efd8875d6c73dca37" ] ||
  fail "FFmpeg response-witness patch differs from the reviewed n9.1 delta"
GENERATED_RESPONSE_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/FFmpeg/0001-response-witness.patch"
[ ! -L "$GENERATED_RESPONSE_PATCH" ] || fail "generated response-witness patch must not be a symlink"
if [ -e "$GENERATED_RESPONSE_PATCH" ]; then
  cmp -s "$RESPONSE_PATCH" "$GENERATED_RESPONSE_PATCH" ||
    fail "existing generated response-witness patch differs: $GENERATED_RESPONSE_PATCH"
fi

# A completed-header observation remains metadata, not current-request/reader authority.
# Validate both new canonical patches and any retry copies before preflight can succeed.
RESPONSE_GENERATION_PATCH="$REPO/scripts/ffmpeg-response-generation.patch"
RESPONSE_GENERATION_PATCH_HASH="$(shasum -a 256 "$RESPONSE_GENERATION_PATCH")"
[ "${RESPONSE_GENERATION_PATCH_HASH%% *}" = "ddfb68b5d7ed3779cfa69a75a28e9d4b17bd4f28529cccf26a005e790da03098" ] ||
  fail "FFmpeg response-generation patch differs from the reviewed delta"
GENERATED_RESPONSE_GENERATION_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/FFmpeg/0002-response-generation.patch"
[ ! -L "$GENERATED_RESPONSE_GENERATION_PATCH" ] || fail "generated response-generation patch must not be a symlink"
if [ -e "$GENERATED_RESPONSE_GENERATION_PATCH" ]; then
  cmp -s "$RESPONSE_GENERATION_PATCH" "$GENERATED_RESPONSE_GENERATION_PATCH" ||
    fail "existing generated response-generation patch differs: $GENERATED_RESPONSE_GENERATION_PATCH"
fi
OBSERVATION_PATCH="$REPO/scripts/mpv-completed-response-observation.patch"
OBSERVATION_PATCH_HASH="$(shasum -a 256 "$OBSERVATION_PATCH")"
[ "${OBSERVATION_PATCH_HASH%% *}" = "c038924be4c9b0ef187e1e9336d201b866dfa6f13457817c6e8c2d484e882e8e" ] ||
  fail "MPV completed-response observation patch differs from the reviewed delta"
GENERATED_OBSERVATION_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0015-completed-response-observation.patch"
[ ! -L "$GENERATED_OBSERVATION_PATCH" ] || fail "generated completed-response observation patch must not be a symlink"
if [ -e "$GENERATED_OBSERVATION_PATCH" ]; then
  cmp -s "$OBSERVATION_PATCH" "$GENERATED_OBSERVATION_PATCH" ||
    fail "existing generated completed-response observation patch differs: $GENERATED_OBSERVATION_PATCH"
fi

# Actual sent-GET evidence only; old source/component profiles remain ineligible.
SENT_FFMPEG_PATCH="$REPO/scripts/ffmpeg-sent-request-evidence.patch"
SENT_MPV_PATCH="$REPO/scripts/mpv-sent-request-evidence.patch"
SENT_FFMPEG_HASH="$(shasum -a 256 "$SENT_FFMPEG_PATCH")"
SENT_MPV_HASH="$(shasum -a 256 "$SENT_MPV_PATCH")"
[ "${SENT_FFMPEG_HASH%% *}" = "a46d2fdf098ec499f7fe8f12d66d6b159c1d49e68b81e3c876ff2c737f73f10c" ] || fail "FFmpeg sent-request evidence patch differs"
[ "${SENT_MPV_HASH%% *}" = "e3840084725be1f4948fb90c6fec87c35d55665f8310854713ebff496e1358bf" ] || fail "MPV sent-request evidence patch differs"
GENERATED_SENT_FFMPEG_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/FFmpeg/0003-sent-request-evidence.patch"
GENERATED_SENT_MPV_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0016-sent-request-evidence.patch"
for generated in "$GENERATED_SENT_FFMPEG_PATCH" "$GENERATED_SENT_MPV_PATCH"; do
  [ ! -L "$generated" ] || fail "generated sent-request evidence patch must not be a symlink"
  if [ -e "$generated" ]; then
    if [ "$generated" = "$GENERATED_SENT_FFMPEG_PATCH" ]; then canonical="$SENT_FFMPEG_PATCH"; else canonical="$SENT_MPV_PATCH"; fi
    cmp -s "$canonical" "$generated" || fail "existing generated sent-request evidence patch differs: $generated"
  fi
done

# Bounded material preparation only; no duplicate open or subtitle-reader activation.
PREFIX_PATCH="$REPO/scripts/mpv-bounded-prefix-request.patch"
PREFIX_HASH="$(shasum -a 256 "$PREFIX_PATCH")"
[ "${PREFIX_HASH%% *}" = "edcfdc7d9d8da7f8a44b19d326a809de844be968cc8061b80744229da801331e" ] || fail "MPV bounded-prefix request patch differs"
GENERATED_PREFIX_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0017-bounded-prefix-request.patch"
[ ! -L "$GENERATED_PREFIX_PATCH" ] || fail "generated bounded-prefix request patch must not be a symlink"
if [ -e "$GENERATED_PREFIX_PATCH" ]; then
  cmp -s "$PREFIX_PATCH" "$GENERATED_PREFIX_PATCH" || fail "existing generated bounded-prefix request patch differs: $GENERATED_PREFIX_PATCH"
fi

# Private original-route observations use a versioned provider ABI. They do not
# authorize a second request, a remote timing reader, or weaker TLS policy.
TRANSPORT_FFMPEG_PATCH="$REPO/scripts/ffmpeg-original-transport-evidence.patch"
TRANSPORT_MPV_PATCH="$REPO/scripts/mpv-original-transport-evidence.patch"
TRANSPORT_FFMPEG_HASH="$(shasum -a 256 "$TRANSPORT_FFMPEG_PATCH")"
TRANSPORT_MPV_HASH="$(shasum -a 256 "$TRANSPORT_MPV_PATCH")"
[ "${TRANSPORT_FFMPEG_HASH%% *}" = "15c5231c606ef4f7d4367e38db1e087cb364c3699b138af2c6cb5cb06eaa2e10" ] || fail "FFmpeg original-transport evidence patch differs"
[ "${TRANSPORT_MPV_HASH%% *}" = "dad7f2d20ea14eb4661ef853978be78806e1b01fce67653e3ffec9b57d4a0e82" ] || fail "MPV original-transport evidence patch differs"
GENERATED_TRANSPORT_FFMPEG_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/FFmpeg/0004-original-transport-evidence.patch"
GENERATED_TRANSPORT_MPV_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0018-original-transport-evidence.patch"
for generated in "$GENERATED_TRANSPORT_FFMPEG_PATCH" "$GENERATED_TRANSPORT_MPV_PATCH"; do
  [ ! -L "$generated" ] || fail "generated original-transport evidence patch must not be a symlink"
  if [ -e "$generated" ]; then
    if [ "$generated" = "$GENERATED_TRANSPORT_FFMPEG_PATCH" ]; then canonical="$TRANSPORT_FFMPEG_PATCH"; else canonical="$TRANSPORT_MPV_PATCH"; fi
    cmp -s "$canonical" "$generated" || fail "existing generated original-transport evidence patch differs: $generated"
  fi
done

# The coherent finite-reader source wave follows the original-transport patches.
# Copy validation is source admission only; the matching native/artifact gates still apply.
# Reject premature EOF on declared or chunked HTTP responses, including a
# missing terminating chunk. Preserve close-delimited responses.
COMPLETENESS_PATCH="$REPO/scripts/ffmpeg-http-completeness.patch"
GENERATED_COMPLETENESS_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/FFmpeg/0006-http-completeness.patch"
COMPLETENESS_HASH="$(shasum -a 256 "$COMPLETENESS_PATCH")"
[ "${COMPLETENESS_HASH%% *}" = "96857ca067657e4619ad836ca41014e3b947ee82b13aee081fd823c9f5120dcc" ] || fail "FFmpeg HTTP completeness patch differs"
[ ! -L "$GENERATED_COMPLETENESS_PATCH" ] || fail "generated HTTP completeness patch must not be a symlink"
if [ -e "$GENERATED_COMPLETENESS_PATCH" ]; then
  cmp -s "$COMPLETENESS_PATCH" "$GENERATED_COMPLETENESS_PATCH" || fail "existing generated HTTP completeness patch differs"
fi

READER_FFMPEG_PATCH="$REPO/scripts/ffmpeg-finite-reference-reader.patch"
READER_MPV_PATCH="$REPO/scripts/mpv-finite-reference-reader.patch"
READER_FFMPEG_HASH="$(shasum -a 256 "$READER_FFMPEG_PATCH")"
READER_MPV_HASH="$(shasum -a 256 "$READER_MPV_PATCH")"
[ "${READER_FFMPEG_HASH%% *}" = "3aa3f61998bba077e956938e4a9443d3725a1e9ea73c95d7d87f7ebd2a6e95cc" ] || fail "FFmpeg finite-reference reader patch differs"
[ "${READER_MPV_HASH%% *}" = "1c61080c31c219b261912930a18950fb231bf4ccbac0a712e594b8034dbd0da2" ] || fail "MPV finite-reference reader patch differs"
GENERATED_READER_FFMPEG_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/FFmpeg/0005-finite-reference-reader.patch"
GENERATED_READER_MPV_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0019-finite-reference-reader.patch"
for generated in "$GENERATED_READER_FFMPEG_PATCH" "$GENERATED_READER_MPV_PATCH"; do
  [ ! -L "$generated" ] || fail "generated finite-reference reader patch must not be a symlink"
  if [ -e "$generated" ]; then
    if [ "$generated" = "$GENERATED_READER_FFMPEG_PATCH" ]; then canonical="$READER_FFMPEG_PATCH"; else canonical="$READER_MPV_PATCH"; fi
    cmp -s "$canonical" "$generated" || fail "existing generated finite-reference reader patch differs: $generated"
  fi
done

# Apple-only audio output fix (Android does not build ao_avfoundation): park the AVFoundation
# data request while mpv has no samples instead of letting the renderer re-enter feed() at once.
FEED_BACKOFF_PATCH="$REPO/scripts/mpv-avfoundation-feed-backoff.patch"
FEED_BACKOFF_HASH="$(shasum -a 256 "$FEED_BACKOFF_PATCH")"
[ "${FEED_BACKOFF_HASH%% *}" = "0a004d7dcba076987eebec2d3b72c2e208870e80f56252a536153640aa2de776" ] || fail "MPV AVFoundation feed-backoff patch differs"
GENERATED_FEED_BACKOFF_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0020-avfoundation-feed-backoff.patch"
[ ! -L "$GENERATED_FEED_BACKOFF_PATCH" ] || fail "generated avfoundation feed-backoff patch must not be a symlink"
if [ -e "$GENERATED_FEED_BACKOFF_PATCH" ]; then
  cmp -s "$FEED_BACKOFF_PATCH" "$GENERATED_FEED_BACKOFF_PATCH" ||
    fail "existing generated avfoundation feed-backoff patch differs: $GENERATED_FEED_BACKOFF_PATCH"
fi

if [ "$PREFLIGHT_ONLY" = "1" ]; then
  echo "build-mpvkit-dvfel: preflight-only checkout and patch validation passed"
  exit 0
fi

CRYPTO_SOURCE_HELPER="$MPVKIT_DIR/Sources/BuildScripts/crypto-release-sources.py"
CRYPTO_GATE_HELPER="$MPVKIT_DIR/Sources/BuildScripts/crypto-chain-gate.py"
CRYPTO_SOURCE_HELPER_SHA256="c2d16a1d6380e3bf0d2bf41acded9b4a22b2ae03bd9cff75f68a4d3c1396adba"
CRYPTO_GATE_HELPER_SHA256="05c1861adfe66038f17589bc6cb593569d29f56daa80cccb10943987aaf6f0b4"
SUBTITLE_SOURCE_HELPER="$MPVKIT_DIR/Sources/BuildScripts/subtitle-release-sources.py"
SUBTITLE_SOURCE_HELPER_SHA256="ecf02d851bcfbdc464cd8bb27b419a654e6ee80a84465c7e0ddab2615d5fe348"
[ -f "$CRYPTO_SOURCE_HELPER" ] && [ ! -L "$CRYPTO_SOURCE_HELPER" ] || fail "crypto release-source helper missing"
[ -f "$CRYPTO_GATE_HELPER" ] && [ ! -L "$CRYPTO_GATE_HELPER" ] || fail "crypto chain gate helper missing"
[ -f "$SUBTITLE_SOURCE_HELPER" ] && [ ! -L "$SUBTITLE_SOURCE_HELPER" ] || fail "subtitle release-source helper missing"
[ "$(shasum -a 256 "$CRYPTO_SOURCE_HELPER" | awk '{print $1}')" = "$CRYPTO_SOURCE_HELPER_SHA256" ] ||
  fail "crypto release-source helper hash is not the resealed parent pin"
[ "$(shasum -a 256 "$CRYPTO_GATE_HELPER" | awk '{print $1}')" = "$CRYPTO_GATE_HELPER_SHA256" ] ||
  fail "crypto chain gate helper hash is not the resealed parent pin"
[ "$(shasum -a 256 "$SUBTITLE_SOURCE_HELPER" | awk '{print $1}')" = "$SUBTITLE_SOURCE_HELPER_SHA256" ] ||
  fail "subtitle release-source helper hash is not the frozen packet pin"

prepare_crypto_sources
prepare_subtitle_sources
# Source/toolchain/vendor bodies are staged and independently admitted first.
# This fixed path contains no resolver/install/download fallback.
python3 "$MPVKIT_DIR/Sources/BuildScripts/dovi-source-build.py" verify "$MPVKIT_DIR"

# Install our mpv-side patch alongside MPVKit's own libmpv patches. SpikeGit.applyPatches (added by
# mpvkit-dvfel.patch) applies that directory in sorted order, so the 0004 prefix guarantees it runs
# after MPVKit's 0001, which is what creates video/out/vulkan/context_moltenvk.m in the first place.
# Copied rather than committed into the patch-of-a-patch above so the mpv diff stays readable and
# reviewable on its own. Existing copies must be byte-identical: an unrelated untracked patch must
# never be silently overwritten during an otherwise pinned rebuild.
copy_exact() {
  local source="$1" destination="$2"
  if [ -e "$destination" ]; then
    cmp -s "$source" "$destination" || fail "existing generated patch differs: $destination"
  else
    cp "$source" "$destination"
  fi
}
copy_exact "$REPO/scripts/mpv-moltenvk-resize.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0004-moltenvk-context-check-events-resize.patch"
copy_exact "$REPO/scripts/mpv-coreaudio-hotplug-lifecycle.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0005-coreaudio-hotplug-lifecycle.patch"
copy_exact "$REPO/scripts/mpv-http-seek-interrupt.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0006-http-seek-interrupt.patch"
# Read-only original-source evidence; this does not enable subtitle alignment or change the C ABI.
copy_exact "$REPO/scripts/mpv-original-local-file-witness.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0009-original-local-file-witness.patch"
# Bounded decoder foundation only; renderer commands and host activation remain separate.
copy_exact "$REPO/scripts/mpv-owned-subtitle-constructor.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0011-owned-subtitle-constructor.patch"
# Exact-ticket primary-slot publication; app caller ownership remains a separate gate.
copy_exact "$REPO/scripts/mpv-owned-subtitle-publication.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0012-owned-subtitle-publication.patch"
# Immutable INITIAL_REQUEST_ONLY prerequisite; no remote reader/node/UI activation.
copy_exact "$REPO/scripts/mpv-original-http-reference-recipe.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0013-original-http-reference-recipe.patch"
# Keep original-source cancellation terminal for retained optional leases; no reader activation.
copy_exact "$REPO/scripts/mpv-original-http-cancel-lifetime.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0014-original-http-cancel-lifetime.patch"
# Owned header observation only; no demux/public/worker reader activation.
copy_exact "$REPO/scripts/mpv-completed-response-observation.patch" \
  "$MPVKIT_DIR/Sources/BuildScripts/patch/libmpv/0015-completed-response-observation.patch"
# Private native header/ABI evidence; no demux or reader activation.
copy_exact "$SENT_MPV_PATCH" "$GENERATED_SENT_MPV_PATCH"
copy_exact "$PREFIX_PATCH" "$GENERATED_PREFIX_PATCH"
copy_exact "$TRANSPORT_MPV_PATCH" "$GENERATED_TRANSPORT_MPV_PATCH"
copy_exact "$READER_MPV_PATCH" "$GENERATED_READER_MPV_PATCH"
copy_exact "$FEED_BACKOFF_PATCH" "$GENERATED_FEED_BACKOFF_PATCH"

# FFmpeg has its own sorted sequence. The finite-reader delta follows the earlier
# evidence producers; it must be built with the matching MPV source family below.
mkdir -p "$MPVKIT_DIR/Sources/BuildScripts/patch/FFmpeg"
copy_exact "$RESPONSE_PATCH" "$GENERATED_RESPONSE_PATCH"
copy_exact "$RESPONSE_GENERATION_PATCH" "$GENERATED_RESPONSE_GENERATION_PATCH"
copy_exact "$SENT_FFMPEG_PATCH" "$GENERATED_SENT_FFMPEG_PATCH"
copy_exact "$TRANSPORT_FFMPEG_PATCH" "$GENERATED_TRANSPORT_FFMPEG_PATCH"
copy_exact "$READER_FFMPEG_PATCH" "$GENERATED_READER_FFMPEG_PATCH"
copy_exact "$COMPLETENESS_PATCH" "$GENERATED_COMPLETENESS_PATCH"

# A prior interrupted experiment installed this retired VortX-only FFmpeg patch as an untracked
# file. Do not delete or overwrite it implicitly; fail with an actionable path instead.
OBSOLETE_PATCH="$MPVKIT_DIR/Sources/BuildScripts/patch/FFmpeg/0001-no-private-secidentity.patch"
[ ! -e "$OBSOLETE_PATCH" ] || fail "remove retired untracked patch before retrying: $OBSOLETE_PATCH"

# GPL variant: VortX consumes the MPVKit-GPL product (libsmbclient + -Dgpl=true).
BUILD_STARTED_MARKER="$(mktemp)"
trap 'rm -f "$BUILD_STARTED_MARKER"' EXIT
run_with_subtitle_sources_readonly "$(cd "$WORK" && pwd -P)" /usr/bin/env swift run --jobs 1 --build-path ./.build --package-path Sources/BuildScripts \
  build enable-gpl platform=ios,tvos,macos version=0.0.0-dvfel

# Post-build source composition gate before artifact/package acceptance. The native
# producer applies these patches inside its build; this is not a precompiler gate.
FFMPEG_RESPONSE_SOURCE="$WORK/dist/FFmpeg-9.1-74e43935"
[ "$(git -C "$FFMPEG_RESPONSE_SOURCE" rev-parse HEAD)" = "74e4393595cf2b5857f0da925c4e0dd74ea306e5" ] ||
  fail "FFmpeg response-witness source has a different upstream pin"
printf '%s  %s\n' 86b00312739e8cde6de4e59b98fc4f881d07e868305da02ac1f30f946a6d3dc1 \
  "$FFMPEG_RESPONSE_SOURCE/libavformat/http.c" | shasum -a 256 -c - ||
  fail "FFmpeg finite-reader source differs from the reviewed n9.1 composition"
# Every affected transport/layout source must come from the same freshly built
# component family. Checking HTTP alone cannot establish this private ABI pair.
printf '%s  %s\n' \
  d6550a6eed6f0737f3d5eb30a35172fd16ad3b60131105c0aba185ca103e8d13 "$FFMPEG_RESPONSE_SOURCE/libavformat/url.h" \
  08afc970c1bc636c6a1e3997349fb8b182106398cf1202f07fa034686466f70c "$FFMPEG_RESPONSE_SOURCE/libavformat/avio.c" \
  cc9c11534ff5017d5931bb06788f95f10e9809953e5ec1cc03114a3a877cdcce "$FFMPEG_RESPONSE_SOURCE/libavformat/tcp.c" \
  0f07be92b62cefb53c6db5552951c658c756fac36ce22b03ccca8a044f1911f2 "$FFMPEG_RESPONSE_SOURCE/libavformat/tls.c" \
  bbde2968fa89c0fc5933ba8e366ac67783767eff80bc1038d1858a0c2d409255 "$FFMPEG_RESPONSE_SOURCE/libavformat/tls.h" \
  3df90e29c83d353a302014ba08969e80b621273412a9e059a7a9d03cd5b046ae "$FFMPEG_RESPONSE_SOURCE/libavformat/tls_securetransport.c" \
  98cf5fa43b0c4e3aab366c0927d1220fc199abd80af84d54e4264b2d4ff4c76f "$FFMPEG_RESPONSE_SOURCE/libavformat/tls_mbedtls.c" \
  a8c74f929942423550dba65f738fd4d2ad2d63d975665f64e6da1b00f5001645 "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_reference_reader.inc" \
  e0ccea8466e28169d0882fd664081baa09d3a39626d5351a31804b6dc4bb4e94 "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_reference_pin.h" \
  adaeb9d58c20ba3305bce4784205c20d6276ba67a758a9ec7207c850c7ba8d87 "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_reference_reader_stream.h" \
  fa5f8e163d9368b30db6a9c7f0c69ed36e91d6a23ca409b7ba468c7d2282751c "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_reference_sparse.h" \
  0e3201c26657765a1e6e7a15fe9db1bcac5cf96a8cb7e9d691533e0f4bf3f15f "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_reference_sparse.inc" | shasum -a 256 -c - ||
  fail "FFmpeg finite-reader source family differs from the reviewed composition"
MPV_OBSERVATION_SOURCE="$WORK/dist/libmpv-0.42.0-b0841e8c"
[ "$(git -C "$MPV_OBSERVATION_SOURCE" rev-parse HEAD)" = "b0841e8c4d156b8403dc1876c4cbd9011eb583f3" ] ||
  fail "MPV response observation source has a different upstream pin"
printf '%s  %s\n' \
  c9fa0d57ff5aef513cea5b1037398624888b9ef13d65c2380d2a8ab845aba849 "$MPV_OBSERVATION_SOURCE/demux/demux.c" \
  110c9aa0f898d126a5dceeb803fcd2c8b7d29c6f23017f571a1d7663822898be "$MPV_OBSERVATION_SOURCE/demux/demux.h" \
  df6861e43945f5228e09fa4389f5db00b10c5adfef31d060e418bab90440e655 "$MPV_OBSERVATION_SOURCE/demux/demux_lavf.c" \
  222ec8920d38971d386470d8172e45a89a52350eb352124ddf954be9409b792b "$MPV_OBSERVATION_SOURCE/demux/reference_reader.c" \
  59d669fb370bc12f01856031b8f9d908eb1d50a927d955ecb1fe0b4484c2407d "$MPV_OBSERVATION_SOURCE/demux/reference_reader.h" \
  ded5dc02785e98934a966de87df4337e4c6aed0275bce26da2017883917f4c8d "$MPV_OBSERVATION_SOURCE/demux/reference_reader_internal.h" \
  becaef445d66e7944fdcd4b5f58a3b362af042aae591b01be0b67699d2283be1 "$MPV_OBSERVATION_SOURCE/stream/stream_lavf.c" \
  1f606a977b55f18fdb9f9fc7f5e4549b5774bef10a06c33b06ab945531909b29 "$MPV_OBSERVATION_SOURCE/stream/reference_source.h" \
  adaeb9d58c20ba3305bce4784205c20d6276ba67a758a9ec7207c850c7ba8d87 "$MPV_OBSERVATION_SOURCE/stream/vortx_reference_reader_stream.h" \
  7755216e0da88e9cb209ba113746d872cd155822a05a4cb54bb076e93ccca42d "$MPV_OBSERVATION_SOURCE/meson.build" \
  014b93845488ef873a4d29c4c8dd4ada69d244626e7a7b38bac82809989c6b29 "$MPV_OBSERVATION_SOURCE/player/owned_subtitle.c" \
  8d2f0ee5c972d1da69213cd80fbe249bcf3f19d9de8a2ef87e241d2f08f06284 "$MPV_OBSERVATION_SOURCE/player/owned_subtitle.h" \
  50f21728b79f4a2ee1a9a7248271b6b493a7505fe8aae967897152aec66a3020 "$MPV_OBSERVATION_SOURCE/player/command.c" \
  23ac96bfedefcab2234afa2a6f329a36fac6735effca6798b4043d777b060217 "$MPV_OBSERVATION_SOURCE/player/reference_owned.inc" \
  63c498dd4bdc9fa9c6d128f1be8f37d7cdf377c853888342897f6639601662f6 "$MPV_OBSERVATION_SOURCE/sub/owned_text_slot.h" \
  92fb7a7d7d5d8497dad82b5b091e9765b43c405ce7b94022add92d85ecb61fff "$MPV_OBSERVATION_SOURCE/sub/osd.c" \
  6e2137b90fe7f2915a528bdd83426448afbd099229f65342dbfd85d1ba1d347b "$MPV_OBSERVATION_SOURCE/sub/dec_sub.c" \
  6606f2627f28b934a385be54bbf1f6a1b8a8fc8ecd903b6784ed705b61edb6c5 "$MPV_OBSERVATION_SOURCE/sub/dec_sub.h" \
  092ebb86c000764be223526b31fd461bdc922fce934191f70bad1e188934220b "$MPV_OBSERVATION_SOURCE/demux/demux_mkv.c" \
  38df7814efc3aa7434e5afe269406a989ab6a5fa22a200aa28149a3ab68e46d9 "$MPV_OBSERVATION_SOURCE/demux/reference_mkv.h" \
  8059cd92571f6d4ee0a0bb141c2b5c610573c4447123b0e1d59da11e9bd6db02 "$MPV_OBSERVATION_SOURCE/demux/reference_mkv_reader.c" \
  4b013b6e794257a576bc01f6becb9d120cb878e0851b2e0bdd2225dcf7b18df2 "$MPV_OBSERVATION_SOURCE/demux/reference_mkv_sparse.h" \
  e36c6a879138b26e125f647c9254b41674b22b338ab12838376fe8d38bdae056 "$MPV_OBSERVATION_SOURCE/demux/reference_mkv_sparse_planner.c" \
  c88597a42186ceb81f45f1f44b3734469cf06889ea3bf91e4853b861943e84fe "$MPV_OBSERVATION_SOURCE/demux/reference_mkv_sparse_planner.h" \
  5deae68bf3c680aa4898ca6c8e0c0e76aa4628bffa693d0ae2d6dd287d9a5e64 "$MPV_OBSERVATION_SOURCE/demux/reference_mkv_sparse_worker.c" \
  fa5f8e163d9368b30db6a9c7f0c69ed36e91d6a23ca409b7ba468c7d2282751c "$MPV_OBSERVATION_SOURCE/stream/vortx_reference_sparse.h" | shasum -a 256 -c - ||
  fail "MPV finite-reader source family differs from the reviewed composition"
printf '%s  %s\n' 1c8d8b7de183861b0a67830a1a38825cce973ea08fdc446e236ab0955754e67d \
  "$MPV_OBSERVATION_SOURCE/audio/out/ao_avfoundation.m" | shasum -a 256 -c - ||
  fail "MPV AVFoundation audio output differs from the reviewed feed-backoff composition"
for private_header in "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_http_request.h" "$MPV_OBSERVATION_SOURCE/stream/vortx_http_request.h"; do
  [ -f "$private_header" ] && [ ! -L "$private_header" ] || fail "private sent-request header must be a regular source file"
  printf '%s  %s\n' d7730cc3492f6eaf6f6f1134fa50331c13e251fb1ddab8e577e1b912b8679dc9 "$private_header" | shasum -a 256 -c - || fail "private sent-request header differs"
done
cmp -s "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_http_request.h" "$MPV_OBSERVATION_SOURCE/stream/vortx_http_request.h" || fail "private sent-request headers disagree"
cmp -s "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_reference_reader_stream.h" "$MPV_OBSERVATION_SOURCE/stream/vortx_reference_reader_stream.h" || fail "private finite-reader headers disagree"
for sparse_header in "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_reference_sparse.h" "$MPV_OBSERVATION_SOURCE/stream/vortx_reference_sparse.h"; do
  [ -f "$sparse_header" ] && [ ! -L "$sparse_header" ] || fail "private sparse header must be a regular source file"
  printf '%s  %s\n' fa5f8e163d9368b30db6a9c7f0c69ed36e91d6a23ca409b7ba468c7d2282751c "$sparse_header" | shasum -a 256 -c - || fail "private sparse header differs"
done
cmp -s "$FFMPEG_RESPONSE_SOURCE/libavformat/vortx_reference_sparse.h" "$MPV_OBSERVATION_SOURCE/stream/vortx_reference_sparse.h" || fail "private sparse headers disagree"

# Assembly reads the per-library release ZIP, not slice scratch directories. Default
# shipping and v1/v2 verifier APIs retain their contracts. The unshipped v3/v4/v5
# cuts remain archival-readable through their own frozen historical verifiers;
# the current verifier explicitly retires those profiles.
# This caller selects the explicit five-source FreeType v8 contract below.
# Refuse to package a stale ZIP after an interrupted or incorrectly cached run.
# Libmpv must be fresh too: a rebuilt FFmpeg archive alone cannot carry the
# CoreAudio lifetime fix. Never silently repackage the old vulnerable player.
for library in Libmpv Libavcodec Libavdevice Libavfilter Libavformat Libavutil Libswresample Libswscale Libplacebo lcms2 Libdav1d Libssl Libcrypto gmp nettle hogweed gnutls Libsmbclient Libunibreak Libfribidi Libharfbuzz Libbluray Libfreetype Libdovi; do
  library_zip="$WORK/dist/release/$library.xcframework.zip"
  [ -f "$library_zip" ] || {
    echo "missing rebuilt artifact: $library_zip" >&2
    exit 1
  }
  [ "$library_zip" -nt "$BUILD_STARTED_MARKER" ] || {
    echo "refusing stale $library ZIP: $library_zip" >&2
    exit 1
  }
done
rm -f "$BUILD_STARTED_MARKER"
trap - EXIT

mkdir -p "$DEST_ROOT"
STAGED_DEST="$(mktemp -d "${DEST}.staged.XXXXXX")"
PREVIOUS_DEST="${DEST}.previous"
trap 'rm -rf "$STAGED_DEST"' EXIT

# Capture the authenticated archive/tree closure into a fresh path before the artifact gate.
"$(command -v python3)" "$CRYPTO_SOURCE_HELPER" verify "$WORK"
CRYPTO_CAPTURE="$WORK/dist/crypto-capture"
[ ! -e "$CRYPTO_CAPTURE" ] && [ ! -L "$CRYPTO_CAPTURE" ] || fail "crypto capture path must be fresh"
"$(command -v python3)" "$CRYPTO_SOURCE_HELPER" capture "$WORK" "$CRYPTO_CAPTURE"
"$(command -v python3)" "$SUBTITLE_SOURCE_HELPER" verify "$WORK"
SUBTITLE_CAPTURE="$WORK/dist/subtitle-capture"
[ ! -e "$SUBTITLE_CAPTURE" ] && [ ! -L "$SUBTITLE_CAPTURE" ] || fail "subtitle capture path must be fresh"
"$(command -v python3)" "$SUBTITLE_SOURCE_HELPER" capture "$WORK" "$SUBTITLE_CAPTURE"
"$(command -v python3)" "$SUBTITLE_SOURCE_HELPER" verify-capture "$SUBTITLE_CAPTURE"

# Compare the two pinned original Shaderc inputs once with the trusted Apple toolchain.
python3 "$HERE/native-media-hosted/evidence.py" apple-shaderc-inputs "$WORK"
python3 "$HERE/native-media-hosted/evidence.py" apple-openssl-builds "$WORK"
python3 "$HERE/native-media-hosted/evidence.py" apple-subtitle-builds "$WORK"
python3 "$HERE/native-media-hosted/evidence.py" apple-dovi-builds "$WORK"
python3 "$HERE/native-media-hosted/evidence.py" apple-dovi-receipt "$WORK/dist/dovi-builds/vortx-dovi-builds.json"
python3 "$HERE/native-media-hosted/evidence.py" apple-subtitle-receipt \
  "$WORK/dist/subtitle-builds/vortx-subtitle-builds.json"
"$HERE/assemble-mpvkit-dvfel.sh" "$WORK" "$STAGED_DEST"
"$(command -v python3)" "$CRYPTO_SOURCE_HELPER" verify "$WORK"
"$(command -v python3)" "$CRYPTO_GATE_HELPER" capture "$WORK" "$STAGED_DEST" \
  --dependency-profile native-upgrades-crypto-chain-v2
"$HERE/verify-mpvkit-dvfel-artifacts.sh" "$STAGED_DEST" \
  --dependency-profile native-upgrades-openssl411-crypto-subtitles-bluray150-freetype2150-libdovi340-mpv042-ffmpeg91-v8 \
  --shaderc-inputs "$WORK/dist/libshaderc-2026.1.0" \
  --openssl-builds "$WORK/dist/openssl/vortx-openssl-builds.json" \
  --crypto-work "$WORK"
# Candidate-only private ABI gate; the universal shipping verifier stays unchanged.
python3 "$HERE/native-media-hosted/evidence.py" apple-sent-abi "$STAGED_DEST"

# Promote only a package that passed every gate. Keep the prior package recoverable
# until the staged move succeeds, so a failed verification or move cannot install a
# known-bad player or destroy the last working one.
rm -rf "$PREVIOUS_DEST"
if [ -e "$DEST" ]; then
  mv "$DEST" "$PREVIOUS_DEST"
fi
if mv "$STAGED_DEST" "$DEST"; then
  rm -rf "$PREVIOUS_DEST"
else
  if [ -e "$PREVIOUS_DEST" ]; then
    mv "$PREVIOUS_DEST" "$DEST"
  fi
  exit 1
fi
trap - EXIT
echo "done -> $DEST"
