#!/bin/zsh
set -euo pipefail

root="${0:A:h:h}"
cd "$root"

build_dir="$root/app/build/featured-hero-playback-quiet"
mkdir -p "$build_dir"

# Compile the REAL hero model and the REAL playback gate with value stubs for the catalog types the seed
# builders read. The test injects a manual clock, so the rotation, interaction resume and seed debounce are
# stepped deterministically; no case waits on wall time, launches the app or touches the network.
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 2 \
  app/SourcesiOS/FeaturedHeroModel.swift \
  app/SourcesShared/FullscreenPlaybackGate.swift \
  app/Tests/FeaturedHeroPlaybackQuietTests.swift \
  -o "$build_dir/runner"
"$build_dir/runner" | tee "$build_dir/run.log"

print 'ok: featured hero playback-quiet behavior passes'
