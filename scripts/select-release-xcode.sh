#!/usr/bin/env bash
# Select the one reviewed Xcode that every Apple lane building the app uses, or fail closed.
#
# Shared by release-tvos.yml (build-tvos), release-packaging-validation.yml (apple-shell-packaging) and
# source-contracts.yml (apple-policies, apple-hotfix-checks). Each job runs it as the first step after checkout,
# before any step that calls swiftc or xcodebuild, so no step ever falls back to the runner image default (Xcode
# 27.1 on the xcode-27 image, whose tvOS and macOS SDKs are 27.0).
#
# The pin is exact on purpose: a release builds only with a reviewed toolchain. Xcode 27.2 build 27B52 ships
# the 27.2 SDKs that AetherEngine 7.82.0 is built against, and AetherEngine 7.53.0 does not compile with them
# (AetherEngine #942). The weak MetalFX load no longer depends on the SDK: AetherEngine 7.82.0 weak-links
# MetalFX itself (AetherEngine #1253), and release-tvos.yml still checks every shipped tvOS Mach-O for it.
# If the image replaces this build, releases stop here until a reviewed bump changes these constants and the
# contract test in scripts/test-release-orchestration-contracts.sh.
set -euo pipefail

readonly XCODE_APP=/Applications/Xcode_27.2.app
readonly XCODE_VERSION=27.2
readonly XCODE_BUILD=27B52
readonly SDK_VERSION=27.2
readonly SDKS=(appletvos appletvsimulator iphoneos iphonesimulator macosx)

fail() {
    echo "::error::$*"
    exit 1
}

[ -n "${GITHUB_ENV:-}" ] || fail "GITHUB_ENV is not set; the selected Xcode cannot reach later steps"
[ -d "$XCODE_APP" ] || fail "the reviewed Xcode $XCODE_VERSION ($XCODE_BUILD) is not installed at $XCODE_APP"
# Resolve the real bundle so a later disk cleanup that compares real paths never deletes the selected Xcode.
XCODE_REAL="$(cd "$XCODE_APP" && pwd -P)"
DEVELOPER="$XCODE_REAL/Contents/Developer"
XCODEBUILD="$DEVELOPER/usr/bin/xcodebuild"
[ -x "$XCODEBUILD" ] || fail "no xcodebuild in $DEVELOPER"
INFO="$(DEVELOPER_DIR="$DEVELOPER" "$XCODEBUILD" -version)" || fail "xcodebuild in $DEVELOPER does not run"
EXPECTED_INFO="Xcode $XCODE_VERSION
Build version $XCODE_BUILD"
[ "$INFO" = "$EXPECTED_INFO" ] ||
    fail "$XCODE_APP reports '$(printf '%s' "$INFO" | tr '\n' ' ')', not Xcode $XCODE_VERSION build $XCODE_BUILD"
for sdk in "${SDKS[@]}"; do
    actual="$(DEVELOPER_DIR="$DEVELOPER" xcrun --sdk "$sdk" --show-sdk-version)" ||
        fail "the $sdk SDK is missing from Xcode $XCODE_VERSION"
    [ "$actual" = "$SDK_VERSION" ] || fail "the $sdk SDK is $actual, not $SDK_VERSION"
done

sudo xcode-select -s "$XCODE_REAL"
# DEVELOPER_DIR wins over the global xcode-select state for xcodebuild, xcrun and swiftc in every later step.
echo "DEVELOPER_DIR=$DEVELOPER" >> "$GITHUB_ENV"
echo "SELECTED_XCODE=$XCODE_REAL" >> "$GITHUB_ENV"
echo "Selected Xcode $XCODE_VERSION ($XCODE_BUILD) at $XCODE_REAL with the $SDK_VERSION SDKs: ${SDKS[*]}"
