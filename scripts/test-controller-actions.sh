#!/usr/bin/env bash
# Game controllers (Apple): the shared action table, input state, seek acceleration, chapter and episode shoulders
# and button glyphs, replayed against scripts/fixtures/controller-actions-v1.json (the Android and web tests replay
# the same file). Then the table and the GameController observer are type checked for Apple TV, Apple TV Lite
# (VORTX_NO_EMBEDDED_SERVER), iPhone and iPad, and Mac, every SF Symbol in the table is checked against each
# platform floor, and the new Swift is searched for closures Xcode 26.6 cannot type. No app build, device,
# controller, saved app data or network; the build directory is removed again when the script ends.
# Usage: scripts/test-controller-actions.sh [path/to/controller-actions-v1.json]
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

fixture="${1:-scripts/fixtures/controller-actions-v1.json}"
[[ -f "$fixture" ]] || fail "fixture not found: $fixture"

mkdir -p app/build
dir=$(mktemp -d "$PWD/app/build/controller-actions.XXXXXX")
cleanup() {
  rm -rf "$dir"
  rmdir app/build 2>/dev/null || true
}
trap cleanup EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

table=app/SourcesShared/ControllerActionTable.swift
owners=app/SourcesShared/ControllerInputOwners.swift
input=app/SourcesShared/GameControllerInput.swift
flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 1 -num-threads 1
  -module-cache-path "$dir/mc")

printf '%s\n' 'Controller action table: the shared fixture replayed on the Mac'
nice -n 15 xcrun swiftc "${flags[@]}" "$table" "$owners" app/Tests/ControllerActionTableTests.swift -o "$dir/table"
"$dir/table" "$fixture"

# The switch is chosen per device (setting.scope "device"). Apple syncs every app setting that is not on the
# device-local list, and the pinned engine's website parser rejects unknown synced keys, so the key must be listed
# there by its exact name. SettingsBackup.swift needs half the app to compile, so its list is read as source.
python3 - "$fixture" app/SourcesShared/SettingsBackup.swift "$table" <<'PY'
import json, re, sys
setting = json.load(open(sys.argv[1]))["setting"]
backup, table = open(sys.argv[2]).read(), open(sys.argv[3]).read()
start = backup.index("static let deviceLocalKeys: Set<String> = [")
local = set(re.findall(r'^\s*"([^"]+)"', backup[start:backup.index("\n    ]", start)], re.M))
declared = re.search(r'static let settingKey = "([^"]+)"', table)
failed = []
if setting.get("scope") != "device": failed.append("the fixture no longer says the switch is per device")
if not declared or declared.group(1) != setting["key"]: failed.append("ControllerActionTable.settingKey is not the fixture key")
if setting["key"] not in local: failed.append(f'{setting["key"]} is not in SettingsBackup.deviceLocalKeys, so it would sync')
for message in failed: print(f"FAIL: {message}")
print(f'device-local: {setting["key"]} stays on the device' if not failed else "device-local: failed")
sys.exit(1 if failed else 0)
PY

# The app targets compile these files on every Apple platform at its floor; Lite builds them with the embedded
# server off. The observer is the only file that imports GameController.
check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck "${flags[@]}" -target "$target" "$@" "$table" "$owners" "$input"
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0

# Every SF Symbol named in the fixture must exist on the oldest system each Apple app supports: a missing
# symbol draws nothing at all.
availability=/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist
if [[ -f "$availability" ]]; then
  plutil -convert json -o "$dir/symbols.json" "$availability"
  python3 - "$fixture" "$dir/symbols.json" <<'PY'
import json, sys
fixture = json.load(open(sys.argv[1]))
catalogue = json.load(open(sys.argv[2]))
releases, symbols = catalogue["year_to_release"], catalogue["symbols"]
floors = {"iOS": (16, 0), "tvOS": (18, 0), "macOS": (14, 0)}
glyphs = fixture["glyphs"]
names = {g["symbol"] for family in glyphs["families"].values() for g in family.values() if g["symbol"]}
names |= {g["symbol"] for g in glyphs["directions"].values() if g["symbol"]}
failed = 0
for name in sorted(names):
    year = symbols.get(name)
    if year is None:
        print(f"FAIL: the symbol {name} does not exist"); failed += 1; continue
    for system, floor in floors.items():
        need = tuple(int(part) for part in releases[year][system].split(".")[:2])
        if need > floor:
            print(f"FAIL: the symbol {name} needs {system} {releases[year][system]}"); failed += 1
print(f"symbol floors: {len(names)} symbols checked against iOS 16, tvOS 18 and macOS 14")
sys.exit(1 if failed else 0)
PY
else
  printf '%s\n' 'symbol floors: skipped, this Mac has no symbol catalogue'
fi

# Xcode 26.6 rejects closures whose type it has to infer from a ternary or a nil-coalescing default.
if grep -nE '\? nil : \{|\?\? \{' "$table" "$owners" "$input"; then fail 'untyped closure after "? nil :" or "??"'; fi
printf '%s\n' 'controller actions: fixture replayed; type-checked on tvOS, tvOS Lite, iOS and macOS'
