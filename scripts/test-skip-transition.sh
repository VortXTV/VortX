#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
work=$(mktemp -d app/build/skip-transition.XXXXXX)
# Compile the real tick and tap handlers against a recording player.
{
  printf '%s\n' 'import Foundation' 'extension SkipTransitionPlayer {'
  sed -n '/^    private func updateCurrentSkip(at /,/^    }/p; /^    private func skipImmediately(/,/^    }/p' \
    app/Sources/PlayerScreen.swift | sed 's/^    private func/    func/'
  # Exercise the exact button closure, including the state captured before a correction.
  printf '%s\n' '    func makeTap(_ segment: SkipSegment) -> () -> Void {'
  sed -n '/^    private func skipPill(_ segment:/,/^        return VStack/{ /let interaction/p; }' app/Sources/PlayerScreen.swift
  printf '%s\n' '        _ = interactionEpoch' '        return { [self] in'
  sed -n '/^    private func skipPill(_ segment:/,/^    }/p' app/Sources/PlayerScreen.swift |
    awk '/Button \{/{action=1; next} /\} label: \{/{exit} action'
  printf '%s\n' '        }' '    }' '}'
} > "$work/Actions.swift"
swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
  app/Sources/Player/SkipSegments.swift app/Tests/SkipTransitionPlaybackTests.swift \
  "$work/Actions.swift" -o "$work/check"
"$work/check"
