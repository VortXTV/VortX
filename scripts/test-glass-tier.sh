#!/bin/zsh
# The Apple glass tier gate: behaviour for every setting, accessibility state and device class, source
# contracts for the Solid, Tint and Liquid paths, and a render probe of Effects Off with its control.
# Settings reach the probe as launch arguments (argument domain only), so nothing is written to disk.
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p app/build
build_dir="app/build/glass-tier.$$.${RANDOM}"
mkdir "$build_dir"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/GlassStyle.swift app/SourcesShared/Theme.swift app/SourcesShared/ThemeManager.swift \
  app/SourcesShared/VisualEffects.swift app/SourcesShared/ReducedMotion.swift app/Sources/Player/PerformanceMode.swift \
  app/Tests/GlassTierTests.swift -o "$build_dir/tier"
"$build_dir/tier" "$PWD"
"$build_dir/tier" --render off -vortx.effects.glass off
"$build_dir/tier" --render on -vortx.effects.glass on
