#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p "${SKIP_TEST_DIR:-app/build}"
work=$(mktemp -d "${SKIP_TEST_DIR:-app/build}/skip-transition.XXXXXX")
# Compile each real tick, tap and cancellation handler against a recording player.
result=0
for platform in touch tv; do
  player=app/Sources/PlayerScreen.swift
  if [[ "$platform" == tv ]]; then player=app/SourcesTV/TVPlayerView.swift; fi
  {
    printf '%s\n' 'import Foundation' 'extension SkipTransitionPlayer {'
    sed -n '/^    private func updateCurrentSkip(at /,/^    }/p; /^    private func skipImmediately(/,/^    }/p;
            /^    private func advancePastClosingCredits(/,/^    }/p;
            /^    private var manualTitleSkip:/,/^    }/p;
            /^    private func updateSkipPrompt(/,/^    }/p; /^    private func skipTo(/,/^    }/p;
            /^    private func autoSkipRemaining(/,/^    }/p; /^    private func cancelAutomaticSkip(/,/^    }/p;
            /^    private var skipPillSegment:/,/^    }/p; /^    private func skipPillSegmentKey(/,/^    }/p' \
      "$player" | sed 's/^    private /    /'
    # Exercise the exact button closure, including the state captured before a correction.
    printf '%s\n' '    func makeTap(_ segment: SkipSegment) -> () -> Void {'
    sed -n '/^    private func skipPill(_ segment:/,/^        return VStack/{ /let interaction/p; }' "$player"
    printf '%s\n' '        _ = interactionEpoch' '        return { [self] in'
    sed -n '/^    private func skipPill(_ segment:/,/^    }/p' "$player" |
      awk '/Button \{/{action=1; next} /\} label: \{/{exit} action'
    printf '%s\n' '        }' '    }' '}'
  } > "$work/Actions.swift"
  echo "Testing $platform"
  swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors -D "$platform" \
    app/Sources/Player/SkipSegments.swift app/Tests/SkipTransitionPlaybackTests.swift \
    "$work/Actions.swift" -o "$work/check"
  "$work/check" || result=1
done
swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
  app/SourcesShared/SkipLookupRequestOwner.swift app/SourcesShared/TheIntroDBV4.swift \
  app/Sources/Player/SkipSegments.swift app/Sources/Player/TitleSkipChoices.swift \
  app/Tests/TitleSkipChoiceTests.swift -o "$work/title-choices"
"$work/title-choices" || result=1
exit "$result"
