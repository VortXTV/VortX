#!/usr/bin/env bash
# Theme files, version 1 (Apple): the strict reader, the contrast floors with their automatic fixes and notes, the
# ranges and size caps, the canonical writer and the custom web styles cleaner, replayed against the shared fixture
# scripts/fixtures/theme-file-v1.json (the Android unit tests and the web tests replay the same file). Then the theme
# file sources are typechecked for iPhone and iPad, Apple TV, Apple TV Lite (VORTX_NO_EMBEDDED_SERVER) and Mac. No app
# build, no network and no saved app data; the build directory is removed again when the script ends.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work_dir=$(mktemp -d "$PWD/app/build/theme-file.XXXXXX")
cleanup() {
  rm -rf "$work_dir"
  rmdir app/build 2>/dev/null || true
}
trap cleanup EXIT
host_arch="$(uname -m)"
case "$host_arch" in arm64|x86_64) ;; *) echo 'Unsupported host architecture' >&2; exit 2 ;; esac
common_flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors
  -j 1 -num-threads 1 -module-cache-path "$work_dir/module-cache")

sources=(app/SourcesShared/ThemeFile.swift app/SourcesShared/ThemeFileColor.swift app/SourcesShared/ThemeFileJSON.swift
  app/SourcesShared/ThemeCSS.swift app/SourcesShared/ThemeFileCopy.swift
  app/SourcesShared/LocalThemeFile.swift app/SourcesShared/ThemeManager.swift)

printf '%s\n' 'Theme files: reader, contrast floors, caps, writer and web styles cleaner (shared fixture)'
nice -n 15 xcrun swiftc "${common_flags[@]}" -target "$host_arch-apple-macosx14.0" -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  "${sources[@]}" app/Tests/ThemeFileChecks.swift -o "$work_dir/checks"
perl -e 'alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' 120 "$work_dir/checks" scripts/fixtures/theme-file-v1.json

# The same sources on every platform the app ships them on, at its floor.
typecheck() {
  local label=$1 sdk=$2 target=$3
  shift 3
  printf 'Typecheck the theme file sources for %s\n' "$label"
  nice -n 15 xcrun swiftc -typecheck "${common_flags[@]}" -target "$target" -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" "$@" \
    "${sources[@]}"
}
typecheck 'iPhone and iPad' iphoneos arm64-apple-ios16.0
typecheck 'Apple TV' appletvos arm64-apple-tvos18.0
typecheck 'Apple TV Lite' appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
typecheck 'Mac' macosx "$host_arch-apple-macosx14.0"
printf '%s\n' 'PASS: the theme file sources typecheck on every Apple platform'

# Xcode 26.6 rejects an untyped closure on the far side of a ternary or nil-coalescing operator.
if grep -nE '\? nil : \{|\?\? \{' "${sources[@]}"; then
  echo 'FAIL: untyped closure after ? nil : or ??' >&2; exit 1
fi
printf '%s\n' 'PASS: no untyped closures after a ternary or nil-coalescing operator'

# Confirm that the tested reader and local store are the ones the application uses.
python3 - <<'PY'
from pathlib import Path

settings = Path("app/SourcesiOS/iOSSettingsView.swift").read_text()
host = Path("app/SourcesiOS/VortXiOSApp.swift").read_text()
editor = Path("app/SourcesiOS/LocalThemeSettings.swift").read_text()
profiles = Path("app/SourcesShared/Profiles.swift").read_text()
assert "LocalThemeSettings()" in settings and ".modifier(LocalThemeHost())" in host
assert ".fileImporter(" in editor and "LocalThemeFile.read(url)" in editor
assert "ProfileStore.shared.sourceBadgeViewer" in editor and ".id(visit)" in editor
assert "visit.save(choice, current: LocalThemeVisit.current)" in editor
assert 'Button("Apply theme") { save(choice) }' in editor and 'Button("Reset to profile appearance") { save(nil) }' in editor
delete = profiles.index("try await CoreBridge.shared.deleteNativeProfile(")
assert "LocalThemeFile.remove(viewerKey: badgeKey)" in profiles[delete:profiles.index("catch {", delete)]
prune = profiles.index("func removeDeletedSourceBadgeChoices()")
assert "LocalThemeFile.remove(viewerKey: prefix + id)" in profiles[prune:profiles.index("private func pruneTombstonedProfiles()", prune)]
assert '"vortx.localTheme.v1."' in Path("app/SourcesShared/SettingsBackup.swift").read_text()
print("PASS: appearance picker, owner, apply, reset and confirmed deletion wiring")
PY
