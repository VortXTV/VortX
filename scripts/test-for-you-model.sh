#!/usr/bin/env bash
set -euo pipefail
# Real ForYouInterests.swift and ForYouDiscover.swift, with VortxJSON and VortxNativeError extracted
# from production sources. No app build, network, account or device.
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/for-you-model.XXXXXX)
trap 'printf "Retained For You model fixture: %s\n" "$dir"' EXIT
{
  printf '%s\n' 'import Foundation'
  sed -n '/^indirect enum VortxJSON/,/^}/p' app/SourcesShared/VortxResourceBridge.swift
  sed -n '/^enum VortxNativeError/,/^}/p' app/SourcesShared/VortxNativeRuntime.swift
  # The real For You validator every peer runs, lifted out of the host preference carrier: from the
  # namespace prefix through the closing brace of `validateForYouField`, with the helpers declared between.
  printf '%s\n' 'enum VortxNativeHostPreferences {'
  awk '/^    static let forYouPrefix = /{on=1} on{print} on&&/^    static func validateForYouField/{tail=1} tail&&/^    }$/{exit}' \
    app/SourcesShared/VortxNativeHostPreferences.swift
  printf '%s\n' '}'
} > "$dir/support.swift"
grep -q 'static func validateForYouField' "$dir/support.swift"
sed -n '/^struct MetaPreview: Identifiable, Decodable, Hashable, Sendable {/,/^}/p' app/SourcesShared/Addon.swift > "$dir/preview.swift"
mkdir -p "$dir/model" "$dir/rows"
for target in model rows; do
  cp "$dir/support.swift" app/SourcesShared/ForYouInterests.swift app/SourcesShared/ForYouDiscover.swift "$dir/$target/"
done
cp app/SourcesShared/HomeRailPreferences.swift "$dir/model/"
cp app/Tests/ForYouModelTests.swift "$dir/model/main.swift"
# The rows model runs against a recording TMDBClient fake defined in its test file.
cp "$dir/preview.swift" app/SourcesShared/ForYouRowsModel.swift "$dir/rows/"
cp app/Tests/ForYouRowsModelTests.swift "$dir/rows/main.swift"
for target in model rows; do
  xcrun swiftc -swift-version 5 -j 1 -num-threads 1 -o "$dir/$target/run" "$dir/$target"/*.swift
  "$dir/$target/run"
done

# Exercise both production stages with synthetic transports and the real Home identity checks.
{
  printf '%s\n' 'import Foundation' 'extension TMDBClient {'
  sed -n '/^    static func recommendations(imdbID:/,/^    }$/p' app/SourcesShared/TMDBClient.swift
  printf '%s\n' '}' 'extension AddonClient {'
  sed -n '/^    static func tmdbSimilar(type:/,/^    }$/p' app/SourcesShared/Addon.swift
  printf '%s\n' '}'
} > "$dir/recommendations.swift"
xcrun swiftc -swift-version 6 -j 1 -parse-as-library -warnings-as-errors \
  "$dir/preview.swift" "$dir/recommendations.swift" app/SourcesShared/HomeProjection.swift \
  app/Tests/RecommendationPreviewTests.swift -o "$dir/recommendations"
"$dir/recommendations"
