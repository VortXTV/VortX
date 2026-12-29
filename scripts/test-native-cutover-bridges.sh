#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
engine=app/Vendor/VortxEngine.xcframework/macos-arm64
mkdir -p app/build
native_test_dir=$(mktemp -d app/build/native-cutover.XXXXXX)
xcrun swiftc -I "$engine/Headers/vortx" -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/VortxNativeRuntime.swift app/SourcesShared/VortxResourceBridge.swift \
  app/SourcesShared/VortxResourceProjection.swift app/Tests/VortxNativeBridgeTests.swift \
  "$engine/libvortx_ffi.a" -framework Security -framework SystemConfiguration \
  -o "$native_test_dir/native-bridges"
"$native_test_dir/native-bridges" test/fixtures/native-resource-contract.json
# With no filter the metadata runner exercises the entire native session fixture,
# including profile changes and Search, using the shared owner history inputs.
bash scripts/test-native-metadata-admission.sh
{
    printf '%s\n' 'import Foundation'
    sed -n '/^final class CoreSearchPublicationFence:/,/^}$/p' app/SourcesShared/CoreBridge.swift
    sed -n '/^struct CoreBoardPageRequest {/,/^}$/p' app/SourcesShared/CoreBridge.swift
} > "$native_test_dir/SearchPublication.swift"
xcrun swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  "$native_test_dir/SearchPublication.swift" app/Tests/CoreSearchPublicationFenceTests.swift \
  -o "$native_test_dir/search-publication"
"$native_test_dir/search-publication"
bash scripts/test-native-bootstrap-archive.sh
xcrun swiftc -warnings-as-errors app/Tests/CoreBridgePublicationFenceContractTests.swift -o "$native_test_dir/publication-contract"
"$native_test_dir/publication-contract"
xcrun swiftc -warnings-as-errors app/SourcesShared/PlaybackMutationOwnershipPolicy.swift \
  app/Tests/PlaybackMutationOwnershipPolicyTests.swift -o "$native_test_dir/playback-ownership"
"$native_test_dir/playback-ownership"
bash test/build-mac-server-resolver.sh
