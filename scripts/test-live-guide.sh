#!/usr/bin/env bash
# TV guide policy: schedules from channel metas, the time window, the cell layout, URLs and channel list.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/live-guide.XXXXXX)
trap 'rm -rf "$dir"' EXIT
xcrun swiftc -parse-as-library -warnings-as-errors app/SourcesShared/LiveGuide.swift app/Tests/LiveGuideTests.swift -o "$dir/guide"
"$dir/guide"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/LiveGuide.swift app/SourcesShared/LiveTVPreferences.swift \
  app/SourcesShared/LiveSportsAgenda.swift app/Tests/LiveSportsAgendaTests.swift -o "$dir/agenda"
"$dir/agenda"
xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
  app/SourcesShared/LiveGuide.swift app/SourcesShared/LiveTVPreferences.swift \
  app/SourcesShared/LiveGuideEditing.swift app/Tests/LiveGuideEditingTests.swift -o "$dir/editing"
"$dir/editing"
xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
  app/SourcesShared/RecommendationFeedback.swift app/Tests/RecommendationFeedbackTests.swift -o "$dir/guide-owner"
"$dir/guide-owner"
