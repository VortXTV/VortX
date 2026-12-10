#!/bin/zsh
set -euo pipefail

root="${0:A:h:h}"
cd "$root"

build_dir="$root/app/build/mac-shell-quiet"
mkdir -p "$build_dir"

# The real policy file plus the runner; the source contracts read the checkout passed on the command line.
nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors -j 2 \
  app/SourcesiOS/DetailEpisodeRenderPolicy.swift \
  app/Tests/MacShellQuietContractTests.swift \
  -o "$build_dir/runner"

# Prove the contracts RED on the commit before this change, when that commit is present locally.
base_ref="c56213a20fe064b0ac1ac0cc8e607c2ef449fea1"
baseline="$build_dir/baseline"
if git cat-file -e "${base_ref}^{commit}" 2>/dev/null; then
  for file in app/SourcesiOS/iOSDetailView.swift app/SourcesiOS/FeaturedHeroView.swift \
              app/SourcesiOS/iOSRootView.swift app/Sources/PlayerScreen.swift \
              app/SourcesShared/GlassStyle.swift app/SourcesShared/Theme.swift; do
    mkdir -p "$baseline/${file:h}"
    git show "${base_ref}:${file}" > "$baseline/$file"
  done
  if "$build_dir/runner" --contracts "$baseline" > "$build_dir/baseline.log" 2>&1; then
    print -u2 "baseline RED control failed: the contracts pass on $base_ref"
    exit 1
  fi
  print "baseline RED confirmed: $(grep '^FAIL' "$build_dir/baseline.log" | head -1)"
else
  print "baseline commit not present; RED control skipped"
fi

"$build_dir/runner" "$root" | tee "$build_dir/run.log"

# Parse every touched production file as a separate gate.
xcrun swiftc -frontend -parse \
  app/SourcesiOS/DetailEpisodeRenderPolicy.swift \
  app/SourcesiOS/iOSDetailView.swift \
  app/SourcesiOS/FeaturedHeroView.swift \
  app/SourcesiOS/iOSRootView.swift \
  app/Sources/PlayerScreen.swift \
  app/SourcesShared/GlassStyle.swift \
  app/SourcesShared/Theme.swift

print 'ok: mac shell quiet behavior, baseline RED, source contracts, and parse gates pass'
