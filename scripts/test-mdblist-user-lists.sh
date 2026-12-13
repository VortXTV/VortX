#!/usr/bin/env bash
# Key-only MDBList lists on Apple: parsing, cursor paging, quota, failures, selection and copy from the shared
# test-fixtures/mdblist-user-lists.json (Android: MdbListUserListsFixtureTest; web: src/lib/mdblist.lists.test.mjs),
# plus the add-on manifest resource recogniser from test-fixtures/addon-manifest-resources.json. Fixtures only:
# nothing here opens a network connection.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d "$PWD/app/build/mdblist-user-lists.XXXXXX")
trap 'rm -rf "$work"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -module-cache-path "$work/mc" \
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
