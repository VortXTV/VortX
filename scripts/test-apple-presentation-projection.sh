#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
IFS= read -r projection_dir < <(mktemp -d app/build/apple-presentation-projection.XXXXXX)

# Compile the production cache, grouping and subscriber. Extract model/builders verbatim
# to avoid linking the app, accounts, storage, player or native engine into this fixture.
node --input-type=module - "$projection_dir" <<'NODE'
import {readFileSync, writeFileSync} from 'node:fs';
import {createRequire} from 'node:module';
const {materialize} = createRequire(import.meta.url)('./test/cw-profile-fixture.cjs');
const dir = process.argv[2];
const read = path => readFileSync(path, 'utf8');
function block(text, start) {
  const begin = text.indexOf(start);
  if (begin < 0) throw new Error(`Missing production declaration: ${start}`);
  const brace = text.indexOf('{', begin);
  let depth = 1, end = brace + 1;
  for (; depth && end < text.length; end++) {
    if (text[end] === '{') depth++;
    if (text[end] === '}') depth--;
  }
  if (depth) throw new Error(`Unterminated production declaration: ${start}`);
  return text.slice(begin, end);
}
const models = read('app/SourcesShared/CoreModels.swift');
const profiles = read('app/SourcesShared/Profiles.swift');
const root = read('app/SourcesiOS/iOSRootView.swift');
const core = read('app/SourcesShared/CoreBridge.swift');
const readyEvent = '.onReceive(core.homeProfilePublished.receive(on: DispatchQueue.main))';
const observer = block(root, readyEvent);
const publication = block(core, 'private func refreshNativeProfiles(');
const assigned = publication.indexOf('nativePublishedAccountGeneration = snapshot.generation');
if (assigned < 0 || publication.indexOf('homeProfilePublished.send(projection)') <= assigned
    || !block(read('app/SourcesTV/HomeView.swift'), readyEvent).includes('target.stillOwnsCurrentContext(core: core)')) {
    throw new Error('Home must receive a checked signal after account publication on each Apple shell');
}
// RailItem exposes the offline download target; this fixture never opens a download, so a
// runner-local inert stand-in keeps the shared models and downloads store out of the compile.
const offlineTargetStub = 'struct DownloadedContinueWatchingTarget { init?(libraryID: String, type: String, cardVideoID: String?, resumeSeconds: Double?, progress: Double, isUpNext: Bool) { return nil } }';
// RailItem.resumeCard only needs the production card's stored fields.
const card = read('app/SourcesShared/AppleCWStart.swift').match(/^struct AppleCWCard: Hashable \{\n(?:    let [^\n]+\n)+/m);
if (!card) throw new Error('Missing production AppleCWCard fields');
const resumeCard = card[0] + '}';
// CoreLink uses the production credit decoder. Only the Home cache fixture already defines CoreMetaItem.
const credit = block(models, 'struct Credit: Equatable, Sendable {');
const declarations = ['enum LiveTypes {', 'struct CoreCWItem:', 'struct CoreLibState:', 'struct CoreMeta:', 'struct CoreLink:']
  .map(start => block(models, start));
declarations.push(`enum CoreMetaItem { ${credit} }`);
declarations.push(block(read('app/SourcesShared/ProfileSync.swift'), 'struct WatchEntry:'));
declarations.push(block(root, 'struct RailItem:'));
declarations.push(block(core, 'final class CoreSearchPublicationFence:'));
declarations.push(block(root, 'final class AppleSearchPresentation:'));
declarations.push(block(read('app/SourcesShared/TitleSearchRefinement.swift'), 'enum SearchRowOrder'));
declarations.push(offlineTargetStub, resumeCard);
writeFileSync(`${dir}/ProductionDeclarations.swift`, 'import Foundation\nimport Combine\n' + declarations.join('\n'));
writeFileSync(`${dir}/ProductionOverlay.swift`, `import Foundation
final class ProfileStore {
  var watch: [String: WatchEntry] = [:]
  var activeID: UUID? = UUID()
  var activeUsesEngineHistory = false
  var cwBuilds = 0
  var libraryBuilds = 0
  ${block(profiles, 'var cwItems:').replace('{', '{ cwBuilds += 1;')}
  ${block(profiles, 'var libraryItems:').replace('{', '{ libraryBuilds += 1;')}
}
struct ProductionHomeProjection {
  let core: CoreBridge
  let profiles: ProfileStore
  var overlayHistory = ApplePresentationPublicationCache<[String: WatchEntry], (cw: [CoreCWItem], library: [CoreCWItem])>()
  ${block(root, 'private func refreshOverlayHistoryProjection()').replace('private func', 'mutating func')}
  ${block(root, 'private var localContinueWatchingItems:').replace('private var', 'var')}
  ${block(root, 'private var homeHistoryKey:').replace('private var', 'var')}
}
`);
const cacheDeclarations = ['enum LiveTypes {', 'struct CoreMeta:', 'struct CoreLink:'].map(start => block(models, start));
cacheDeclarations.push(`extension CoreMetaItem { ${credit} }`);
cacheDeclarations.push(block(read('app/SourcesShared/ProfileSync.swift'), 'struct WatchEntry:'));
cacheDeclarations.push(block(root, 'struct RailItem:'));
for (const start of ['private struct iOSCWProducerProvenance:', 'private struct iOSCWRenderSnapshot',
                     'private struct iOSCWPresentationSnapshot', 'private func cinemaHistoryRailItem(']) {
  cacheDeclarations.push(block(root, start).replace('private ', ''));
}
cacheDeclarations.push(block(read('app/SourcesShared/TitleSearchRefinement.swift'), 'enum SearchRowOrder'));
cacheDeclarations.push(offlineTargetStub, resumeCard);
writeFileSync(`${dir}/HomeCacheDeclarations.swift`, 'import Foundation\n' + cacheDeclarations.join('\n'));
const fixtureStubs = read('app/Tests/HomeContinueWatchingFixtureStubs.swift')
  .replace('var library: CoreLibrary?', 'var library: CoreLibrary?\n    var boardRows: [FixtureBoardRow] = []\n    var metaDetails: FixtureMetaDetails?')
  .replace('struct CoreLibState {', 'struct CoreLibState {\n    let flaggedWatched = 0\n    let timesWatched = 0')
  .replace('struct CoreCWItem {', 'struct CoreCWItem {\n    var genres: [String]? { nil }');
// Record diagnostics in RAM so the Home cache test can read exactly what a waiting placeholder logs.
const inertDiagnostics = 'enum DiagnosticsLog { static func log(_ category: String, _ message: String) {} }';
if (fixtureStubs.split(inertDiagnostics).length !== 2) throw new Error('Missing unique fixture DiagnosticsLog');
const recordingStubs = fixtureStubs.replace(inertDiagnostics, `enum DiagnosticsLog {
    private static let lock = NSLock()
    private static var recorded: [String] = []
    static var lines: [String] { lock.lock(); defer { lock.unlock() }; return recorded }
    static func log(_ category: String, _ message: String) { lock.lock(); recorded.append("[" + category + "] " + message); lock.unlock() }
}`);
const homeFixture = materialize(profiles, recordingStubs);
writeFileSync(`${dir}/HomeCacheFixtureStubs.swift`, homeFixture.source);
writeFileSync(`${dir}/HomeCacheFixtureStubs.binding.json`, JSON.stringify(homeFixture.receipt, null, 2) + '\n');
const refresh = block(root, 'private func refreshContinueWatchingPresentation(').replace('private ', '')
  .replace('snapshot = HomeContinueWatchingSelection.current', 'HomeCacheCounters.selectionPasses += 1\n            snapshot = HomeContinueWatchingSelection.current')
  .replace('let items = selection.items.map', 'HomeCacheCounters.cardPasses += 1\n        let items = selection.items.map');
writeFileSync(`${dir}/ProductionHomeCache.swift`, `import Foundation
@MainActor final class ProductionHomePresentation {
  let core: CoreBridge
  let profiles: ProfileStore
  // The fixture only supplies visible catalogue rows.
  var visibleHomeRows: [FixtureBoardRow] { core.boardRows }
  var overlayHistory = ApplePresentationPublicationCache<[String: WatchEntry], (cw: [CoreCWItem], library: [CoreCWItem])>()
  var cachedContinueWatching: iOSCWPresentationSnapshot?
  struct PlaybackGate { var playerActive = false }
  var playbackGate = PlaybackGate()
  func profilePublished(_ target: PlaybackMutationTarget) ${observer.slice(readyEvent.length).trim().replace('{ target in', '{')}
  init(core: CoreBridge, profiles: ProfileStore) { self.core = core; self.profiles = profiles }
  ${block(root, 'private var localContinueWatchingItems:').replace('private ', '')}
  ${block(root, 'private var continueWatchingSnapshot:').replace('private ', '')}
  ${block(root, 'private var continueWatchingRenderSnapshot:').replace('private ', '')}
  ${refresh}
  ${block(root, 'private func refreshContinueWatchingAfterHistoryReceipt()').replace('private ', '')}
}
`);
NODE

nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library -warnings-as-errors \
  "$projection_dir/ProductionDeclarations.swift" "$projection_dir/ProductionOverlay.swift" \
  app/SourcesShared/ContinueWatchingDedupe.swift app/SourcesShared/ContinueWatchingPreferences.swift \
  app/SourcesiOS/ApplePresentationProjection.swift app/Tests/ApplePresentationProjectionTests.swift \
  -o "$projection_dir/projection"
"$projection_dir/projection" "$PWD" | tee "$projection_dir/fixture.log"
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -whole-module-optimization -parse-as-library -warnings-as-errors \
  "$projection_dir/HomeCacheFixtureStubs.swift" "$projection_dir/HomeCacheDeclarations.swift" \
  "$projection_dir/ProductionHomeCache.swift" app/Tests/AppleHomePresentationCacheTests.swift \
  app/SourcesShared/PlaybackMutationOwnershipPolicy.swift app/SourcesShared/ExternalSyncSessionPolicy.swift \
  app/SourcesShared/TraktScrobbleProgressPolicy.swift app/SourcesShared/TraktArtworkPolicy.swift \
  app/SourcesShared/TraktContinueWatchingFold.swift app/SourcesShared/ContinueWatchingPreferences.swift \
  app/SourcesShared/ProfileDiscoveryPreferences.swift app/SourcesShared/SIMKLContinueWatching.swift \
  app/SourcesShared/SIMKLContinueWatchingShadow.swift app/SourcesShared/TraktPlaybackShadow.swift \
  app/SourcesShared/HomeContinueWatchingSelection.swift app/SourcesiOS/ApplePresentationProjection.swift \
  -o "$projection_dir/home-cache"
"$projection_dir/home-cache" | tee "$projection_dir/home-cache.log"
nice -n 15 xcrun swiftc -frontend -parse -num-threads 1 app/SourcesiOS/iOSRootView.swift app/SourcesiOS/iOSBrowseGridView.swift \
  app/SourcesShared/ProfilesView.swift app/SourcesShared/HomeContinueWatchingSelection.swift
printf '%s\n' "Retained projection receipt: $projection_dir"
