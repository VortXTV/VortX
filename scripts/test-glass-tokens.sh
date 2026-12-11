#!/bin/zsh
# Apple half of the shared glass-token parity contract (docs/design/glass-tokens.json). The Android and
# web halves run in their own unit suites. Compiles the production glass sources for the macOS host.
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p app/build
build_dir="app/build/glass-tokens.$$.${RANDOM}"
mkdir "$build_dir"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/GlassStyle.swift app/SourcesShared/Theme.swift app/SourcesShared/ThemeManager.swift \
  app/SourcesShared/VisualEffects.swift app/SourcesShared/ReducedMotion.swift app/Sources/Player/PerformanceMode.swift \
  app/Tests/GlassTokensParityTests.swift -o "$build_dir/parity"
"$build_dir/parity" "$PWD"
