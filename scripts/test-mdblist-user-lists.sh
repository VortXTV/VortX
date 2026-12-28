#!/usr/bin/env bash
# Key-only MDBList lists on Apple: parsing, cursor paging, quota, failures, selection and copy from the shared
# test-fixtures/mdblist-user-lists.json (Android: MdbListUserListsFixtureTest; web: src/lib/mdblist.lists.test.mjs),
# plus the add-on manifest resource recogniser from test-fixtures/addon-manifest-resources.json. Fixtures only:
# nothing here opens a network connection.
set -euo pipefail
cd "$(dirname "$0")/.."

# The chosen lists stay on the device. Both apps sync every app setting that is not on their device-local list,
# and the pinned engine's website parser rejects unknown synced keys, so the key must be listed on both by its
# exact name. SettingsBackup.swift needs half the app to compile, so both lists are read as source.
python3 - test-fixtures/mdblist-user-lists.json app/SourcesShared/SettingsBackup.swift \
    android/app/src/main/kotlin/com/vortx/android/backup/SettingsBackup.kt <<'PY'
import json, re, sys
key = json.load(open(sys.argv[1]))["shownListsKey"]
def listed(path, opener, closer):
    source = open(path).read()
    start = source.index(opener)
    return set(re.findall(r'^\s*"([^"]+)"', source[start:source.index(closer, start)], re.M))
apple = listed(sys.argv[2], "static let deviceLocalKeys: Set<String> = [", "\n    ]")
android = listed(sys.argv[3], "val DEVICE_LOCAL_KEYS: Set<String> = setOf(", "\n    )")
failed = [name for name, keys in (("Apple SettingsBackup.deviceLocalKeys", apple), ("Android SettingsBackup.DEVICE_LOCAL_KEYS", android)) if key not in keys]
for name in failed: print(f"FAIL: {key} is not in {name}, so it would sync")
print("FAIL: device-local check" if failed else f"PASS: {key} stays on the device on Apple and Android")
sys.exit(1 if failed else 0)
PY

mkdir -p app/build
work=$(mktemp -d "$PWD/app/build/mdblist-user-lists.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -module-cache-path "$work/mc" \
    -D MDBLIST_MODEL_FIXTURES app/SourcesShared/ServiceHealthHistory.swift app/SourcesShared/MDBListMyLists.swift app/Tests/MDBListModelFixtureServices.swift \
    app/SourcesShared/MDBListUserLists.swift app/Tests/MDBListUserListsTests.swift \
    -o "$work/mdblist-user-lists"
"$work/mdblist-user-lists"
if [ -f app/Tests/AddonManifestResourcesTests.swift ]; then
  xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
      -module-cache-path "$work/mc" \
      app/SourcesShared/AddonManifestResources.swift app/Tests/AddonManifestResourcesTests.swift \
      -o "$work/addon-manifest-resources"
  "$work/addon-manifest-resources"
fi
