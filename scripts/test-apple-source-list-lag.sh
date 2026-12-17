#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source_list_mode=${1:-run}
case "$source_list_mode" in run|--prepare-only) ;; *) exit 2 ;; esac
mkdir -p app/build
source_list_dir=$(mktemp -d "$PWD/app/build/apple-source-list-lag.XXXXXX")
node - "$source_list_dir" <<'NODE'
const fs = require('node:fs'), cp = require('node:child_process'), crypto = require('node:crypto');
const out = process.argv[2];
const path = 'app/SourcesiOS/iOSDetailView.swift';
const baselineRef = '93a0af6ab26d376ac47fabc00883b4451741dc06';
// The diagnostic copy was localised after the performance baseline.
const diagnosticRef = '11d350f90dd78ae7304afb3b6f57d291f352ea43';
const at = ref => cp.execFileSync('git', ['-C', process.cwd(), 'show', ref + ':' + path], {encoding: 'utf8', maxBuffer: 2 * 1024 * 1024});
const baseline = at(baselineRef), diagnostics = at(diagnosticRef);
const current = fs.readFileSync(path, 'utf8');
const tv = fs.readFileSync('app/SourcesTV/DetailView.swift', 'utf8');
const fixture = fs.readFileSync('app/Tests/AppleSourceListLagTests.swift', 'utf8');
function block(source, marker) {
  const begin = source.indexOf(marker);
  if (begin < 0) throw new Error(`Missing production declaration: ${marker}`);
  const open = source.indexOf('{', begin);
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
  throw new Error(`Unbalanced production declaration: ${marker}`);
}
const markers = ['enum SourceSort:', 'private func sortedStreams(', 'private var visibleGroups:', 'private var windowedPlan:'];
const consumers = [
  ['movie', '@ViewBuilder private var sourceSection:'],
  ['live', '@ViewBuilder private var liveSourceSection:'],
  ['episode', 'private func sourceListView('],
];
const receipt = {baselineRef, diagnosticRef, diagnosticSHA256: crypto.createHash('sha256').update(diagnostics).digest('hex'), sourcePath: path, note: 'Actual production declarations and consumer expressions, controlled values/parsing counters; no app, accounts, storage, networking or private engine.', inputs: {}};
for (const [label, source] of [['Baseline', baseline], ['Current', current]]) {
  const methods = markers.map(marker => block(source, marker));
  if (source.includes('private func stableDescendingStreams<')) methods.push(block(source, 'private func stableDescendingStreams<'));
  if (label === 'Current') {
    const button = block(source, 'private func showMoreButton(');
    const list = block(source, 'private var groupedList:');
    const label = block(source, 'private struct SourceLoadingLabel:');
    const inputs = block(source, 'extension iOSSourceList: @MainActor Equatable');
    if (!label.includes('@VisibleCore private var core') || !label.includes('core.streamLoadProgress(forStreamId: $0)')
        || !label.includes('?? core.streamLoadProgress()') || !list.includes('SourceRowContent {')
        || !inputs.includes('lhs.progressStreamID == rhs.progressStreamID') || inputs.includes('lhs.progress ==')
        || !inputs.includes('lhs.groups == rhs.groups') || !inputs.includes('lhs.sourceRows == rhs.sourceRows')
        || !inputs.includes('lhs.sourcesSettled == rhs.sourcesSettled'))
      throw new Error('Progress must redraw only its label and retain exact source updates');
    if (!source.includes('private typealias SourceRow = SourceQuickFilterPolicy.Row') ||
        !source.includes('private static let sourceWindowInitial = 100\n') ||
        !source.includes('private static let sourceWindowStep = 100\n') ||
        !list.includes('showMoreButton(wg)') ||
        !button.includes('sourceWindow.showMore(id: group.id, shown: shown, total: total, step: Self.sourceWindowStep)') ||
        !/sourceWindow\.showAcross\(unfinished\.map \{ \(\$0\.id, \$0\.rows\.count, \$0\.group\.streams\.count\) \},\s*step: Self\.sourceWindowStep\)/.test(list))
      throw new Error('Missing production source row or window wiring');
  }
  const expressions = consumers.map(([name, marker]) => {
    const body = block(source, marker);
    const match = body.match(/states:\s*([^\n]+),\s*\n\s*sourcesSettled:/);
    if (!match || !body.includes('sourcesSettled: sourceList.isSettled')) throw new Error(`Missing ${name} production states/settlement wiring`);
    if (label === 'Current' && !body.includes('progressStreamID: ' + (name === 'episode' ? 'shownVideo.id' : 'nil')))
      throw new Error('Wrong loading scope for ' + name);
    if (!body.includes('.equatable()')) throw new Error(`Missing ${name} Equatable publication gate`);
    return `func ${name}States(_ suspended: Bool) -> [CoreBridge.StreamAddonState] { return ${match[1]} }`;
  });
  const rows = [label === 'Baseline' ? block(source, 'private struct SourceRow:') : source.match(/^private typealias SourceRow = SourceQuickFilterPolicy\.Row$/m)[0],
    block(source, 'private struct WindowedGroup:')];
  const tvMethods = label === 'Current' ? ['private struct SourcePage:', 'private struct SourceDisplay {',
    'private func sourceDisplay(_ visible:'].map(marker => block(tv, marker)) : [];
  const combined = fixture.replace('// PRODUCTION_ROWS', rows.join('\n'))
    .replace('// PRODUCTION_TV_DISPLAY', tvMethods.join('\n'))
    .replace('// PRODUCTION_METHODS', methods.join('\n'))
    .replace('// PRODUCTION_CONSUMERS', expressions.join('\n'));
  fs.writeFileSync(`${out}/${label}.swift`, combined);
  fs.writeFileSync(`${out}/${label}.source`, source);
  receipt.inputs[label] = {sourceSHA256: crypto.createHash('sha256').update(source).digest('hex'), extractedSHA256: crypto.createHash('sha256').update(combined).digest('hex')};
}
// Compare all displayed diagnostics with the exact pre-window, localised implementation.
for (const marker of ['@ViewBuilder private var emptyState:', '@ViewBuilder private var unresolvedFooter:', 'private var erroredAddons:', 'private var emptyAddons:']) {
  if (block(current, marker) !== block(diagnostics, marker)) throw new Error(`Unexpected diagnostic rendering change: ${marker}`);
}
if ((current.match(/states:\s*/g) || []).length !== 4) throw new Error('Unexpected source diagnostic consumer count');
receipt.inputs.Fixture = crypto.createHash('sha256').update(fixture).digest('hex');
fs.writeFileSync(`${out}/source-receipt.json`, JSON.stringify(receipt, null, 2) + '\n');
NODE
node scripts/extract-source-quick-filter-models.cjs "$PWD" > "$source_list_dir/Models.swift"
printf 'Retained source-list fixture %s\n' "$source_list_dir"
if [[ "$source_list_mode" == --prepare-only ]]; then exit 0; fi
models=("$source_list_dir/Models.swift" app/SourcesShared/UsenetStreamValidation.swift)
policy=(app/SourcesShared/SourceSortPolicy.swift app/SourcesShared/CloudSourceOrder.swift app/SourcesShared/SourceSearch.swift app/SourcesShared/SourceQuickFilterPolicy.swift)
xcrun swiftc -j 2 -swift-version 6 -strict-concurrency=complete -parse-as-library -warnings-as-errors \
    -D PINNED_BASELINE "${models[@]}" "$source_list_dir/Baseline.swift" -o "$source_list_dir/baseline"
set +e
"$source_list_dir/baseline" | tee "$source_list_dir/baseline.log"
source_list_red_status=${PIPESTATUS[0]}
set -e
if [[ "$source_list_red_status" == 0 ]] || ! rg -q 'FAIL movie diagnostic acquisition gate' "$source_list_dir/baseline.log" \
    || ! rg -q 'FAIL size no parsing after exhausted budget' "$source_list_dir/baseline.log" \
    || ! rg -q 'FAIL seeders comparator keys parsed once per stream' "$source_list_dir/baseline.log"; then
    printf '%s\n' 'Expected baseline RED evidence is missing' >&2
    exit 1
fi
printf '%s\n' 'Baseline RED confirmed from exact pinned production expressions and display methods'
xcrun swiftc -j 2 -swift-version 6 -strict-concurrency=complete -parse-as-library -warnings-as-errors \
    "${models[@]}" "${policy[@]}" "$source_list_dir/Current.swift" -o "$source_list_dir/current"
"$source_list_dir/current" | tee "$source_list_dir/current.log"
xcrun swiftc -frontend -parse app/SourcesiOS/iOSDetailView.swift
shasum -a 256 "$source_list_dir/Baseline.swift" "$source_list_dir/Current.swift" \
    "$source_list_dir/baseline.log" "$source_list_dir/current.log" "$source_list_dir/source-receipt.json" \
    "${models[@]}" "${policy[@]}" scripts/extract-source-quick-filter-models.cjs \
    scripts/test-apple-source-list-lag.sh app/Tests/AppleSourceListLagTests.swift > "$source_list_dir/hashes.sha256"
printf 'PASS actual-source RED/GREEN, consumer wiring and production parse; retained %s\n' "$source_list_dir"
