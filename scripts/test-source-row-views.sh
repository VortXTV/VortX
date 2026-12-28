#!/usr/bin/env bash
# Type checks the source row badge styles, the Apple TV, iPhone/iPad and Mac source row badge views, and the
# two production rows that place them (the Apple TV streamLabel method and iOSStreamLabel, extracted from the
# detail views as written) per platform SDK (tvOS 18, iOS 16, macOS 14), with the real ranker and FlowLayout
# and signature stubs for the theme and glass (app/Tests/SourceRowViewStubs.swift). Swift 6 with complete
# strict concurrency, as the app targets build. It first runs the source contract for the pill order, the row
# modes, the Apple TV pill fit and the pill styles (app/Tests/SourceRowBadgeContractTests.swift), which a type
# check cannot see. No app build, device, network or account.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
dir=$(mktemp -d app/build/source-row-views.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"
/usr/bin/nice -n 15 swift app/Tests/SourceRowBadgeContractTests.swift "$PWD"
node scripts/extract-ranking-cache-fixtures.cjs "$PWD" > "$dir/Fixtures.swift"
node - "$dir" <<'NODE'
const fs = require('node:fs');
const out = process.argv[2];
function block(path, marker) {
  const source = fs.readFileSync(path, 'utf8');
  const begin = source.indexOf(marker);
  if (begin < 0 || source.indexOf(marker, begin + 1) >= 0) throw new Error(`Expected one ${marker} in ${path}`);
  const open = source.indexOf('{', begin + marker.length - 1);
  let depth = 0, quoted = false, escaped = false, lineComment = false;
  for (let i = open; i < source.length; i++) {
    const c = source[i], n = source[i + 1];
    if (lineComment) { if (c === '\n') lineComment = false; continue; }
    if (quoted) { if (escaped) escaped = false; else if (c === '\\') escaped = true; else if (c === '"') quoted = false; continue; }
    if (c === '/' && n === '/') { lineComment = true; i++; continue; }
    if (c === '"') { quoted = true; continue; }
    if (c === '{') depth++;
    if (c === '}' && --depth === 0) return source.slice(begin, i + 1);
  }
  throw new Error(`Unbalanced ${marker} in ${path}`);
}
fs.writeFileSync(`${out}/NZBReleaseSize.swift`, `import SwiftUI
${block('app/SourcesShared/SourceProviderRecoveryControls.swift', 'struct NZBReleaseSize: View {')}
`);
const tvRow = block('app/SourcesTV/DetailView.swift', '    private func streamLabel(');
fs.writeFileSync(`${out}/TVStreamLabel.swift`, `import SwiftUI
// The Apple TV detail view's row label as written; the harness supplies the view's compactLabels setting.
@MainActor struct TVStreamLabelHarness {
    var compactLabels = false
${tvRow}
    func row(_ stream: CoreStream) -> some View { streamLabel("Add-on", stream, enabled: true) }
}
`);
fs.writeFileSync(`${out}/iOSStreamLabel.swift`, `import SwiftUI
// The iPhone, iPad and Mac row label as written.
${block('app/SourcesiOS/iOSDetailView.swift', 'struct iOSStreamLabel: View {')}
`);
NODE
shared=(
  "$dir/Fixtures.swift" "$dir/NZBReleaseSize.swift" app/Tests/SourceRowViewStubs.swift
  app/SourcesShared/RankingMemo.swift app/SourcesShared/StreamRanking.swift app/SourcesShared/SourceTitleMatch.swift
  app/SourcesShared/UsenetStreamValidation.swift app/SourcesShared/SourceSettlementPolicy.swift
  app/Sources/Player/AudioLanguagePolicy.swift app/SourcesShared/FlowLayout.swift
  app/SourcesShared/SourceBadgeGlyphs.swift app/SourcesShared/SourceBadgeRules.swift app/SourcesShared/SourceBadgeColours.swift
  app/SourcesShared/AddonDisplayText.swift app/SourcesShared/SourceRowBadges.swift app/SourcesShared/UsenetReleaseMemory.swift
)
check() {
  local sdk=$1 target=$2
  shift 2
  /usr/bin/nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck -swift-version 6 -strict-concurrency=complete \
    -module-cache-path "$dir/mc" -target "$target" "$@"
  printf 'type-checked: %s\n' "$target"
}
phone=(app/SourcesiOS/iOSSourceRowBadges.swift app/SourcesShared/SourcePresentationPolicy.swift "$dir/iOSStreamLabel.swift")
check appletvos arm64-apple-tvos18.0 "${shared[@]}" app/SourcesTV/TVSourceRowBadgeLine.swift "$dir/TVStreamLabel.swift"
check iphoneos arm64-apple-ios16.0 "${shared[@]}" "${phone[@]}"
check macosx arm64-apple-macos14.0 "${shared[@]}" "${phone[@]}"
echo "source row views: type-checked on tvOS, iOS and macOS"
