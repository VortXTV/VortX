#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {spawnSync} from 'node:child_process';

// Compile actual macOS cache/worker and show/clear methods against disposable 2x2 images.
// No app/package build, playback, network, live cache or account access.
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const fixtureRoot = process.env.TRICKPLAY_TEST_OUTPUT ?? path.join(root, 'app/build');
fs.mkdirSync(fixtureRoot, {recursive:true});
const dir = fs.mkdtempSync(path.join(fixtureRoot, 'trickplay-local-read.'));
const source = fs.readFileSync(path.join(root, 'app/SourcesShared/ScrubThumbnails.swift'), 'utf8');
function section(start, end) {
  const a = source.indexOf(start), b = source.indexOf(end, a + start.length);
  if (a < 0 || b <= a) throw Error('Production extraction boundary changed: ' + start);
  return source.slice(a, b);
}
const fallback = section('    #if VORTX_AETHER_ENGINE\n    /// Fills only a still-missing preview', '    private func showHostedCrop(');
if (!fallback.includes("UserDefaults.standard.object(forKey: VortXAetherFeatures.scrubKey)"))
  throw Error('Refusing to exercise renderer cache with live preferences');
const isolatedFallback = fallback.replace('UserDefaults.standard.object(forKey: VortXAetherFeatures.scrubKey)',
                                            'AetherEngineController.allowsScrubPreviews as Any');
const show = section('    func show(time: Double)', '    nonisolated static func decodeCapturedFrame');
const accept = section('    private func accept(_ next:', '    func beginCapture(');
const observe = section('    func observeNativeCaptureDuration(', '    private func cancelDurableCaptureSet()');
const hostedRequest = section('    func requestPreview(at time:', '    private static let localFrameCache');
const hosted = section('    func retireHostedPreview()', '    #if VORTX_AETHER_ENGINE');
const hostedCrop = section('    private func showHostedCrop(', '    /// A missing hosted cue');
const fetch = 'claim.preview.fetch(current: admitted)';
if (!hosted.includes(fetch)) throw Error('Refusing to start with an unverified preview transport');
const fakeTransport = hosted.replace(fetch, 'claim.preview.fetch(current: admitted, read: { url, _ in await HostedDragFixture.shared.read(url) })');
const byteFloor = section('enum TrickplayFrameByteFloor {', '#if !TRICKPLAY_BYTEFLOOR_TESTING');
const common = fs.readFileSync(path.join(root, 'app/SourcesShared/CommunityTrickplay.swift'), 'utf8');
const imageHelpers = common.slice(common.indexOf('extension ScrubImage {'), common.lastIndexOf('\n#endif'));
for (const host of ['app/Sources/PlayerScreen.swift', 'app/SourcesTV/TVPlayerView.swift']) {
  const text = fs.readFileSync(path.join(root, host), 'utf8');
  const start = text.indexOf('private func maybeCaptureLocalTrickplay(at time: Double)');
  const gate = text.indexOf('TrickplayCaptureCadencePolicy.shouldCapture', start);
  const branch = text.indexOf('scrubThumbnails.captureAether(at: time', gate);
  const ordinary = text.indexOf('currentLocalTrickplayCaptureDecision()', start);
  if (start < 0 || gate <= start || branch <= gate || ordinary <= branch ||
      !text.slice(branch, ordinary).includes('return\n        }\n        #endif'))
    throw Error('Aether must sample only after the cadence gate and bypass community capture in ' + host);
}
const cancel = section('    private func cancelPendingLocalRead()', '    func configure(localCacheKey: String?)');
for (const required of [
  'cancelPendingLocalRead()\n        retireCommunityUploadIfNeeded()',
  'pendingLocalReadLease?.cancel()',
  'hostedTask?.cancel()',
  'let latest = self.activeScrubTime',
  'self.showHostedCrop(at: latest)',
  'self.previewCurrent?() == true',
]) if (!source.includes(required)) throw Error('Preview lifecycle wiring missing: ' + required);
for (const required of ['metadata.matchesPreviewTimeline', 'savedPreviewCovers(time, visit: visit)',
  'savedVisit == claim, self.savedEpoch == epoch', 'previewCurrent?() == true', 'canReadSavedPreviews'])
  if (!source.includes(required)) throw Error('Missing saved preview boundary: ' + required);
for (const disallowed of ['.nearestCrop(', 'CommunityTrickplay.resolveIMDbID('])
  if (source.includes(disallowed)) throw Error('An unverified sheet or lookup can enter preview selection: ' + disallowed);
if (show.indexOf('cancelPendingLocalRead()') > show.indexOf('Self.localFrameCache.exactMemoryImage'))
  throw Error('A new scrub must retire its preceding read before any fast path');
let cache = source.slice(source.indexOf('private enum LocalTrickplayFramePolicy'), source.lastIndexOf('\n#endif'));
if (!cache.startsWith('private enum LocalTrickplayFramePolicy')) throw Error('Cache extraction changed');
// Access changes only: all production selection, I/O, decoding, queueing and lease checks remain intact.
cache = cache.replaceAll(/private (enum|struct|final class) (LocalTrickplay\w+)/g, '$1 $2')
  .replace('private let ioQueue =', 'let ioQueue =');
const harness = `
enum VortXAetherFeatures { static let defaultScrubStills = true }
@MainActor final class AetherEngineController {
    static var allowsScrubPreviews = true
    var request: ((NSImage) -> Void)?
    var needsConservativePreviewCadence = true
    var periodic = [Double]()
    func requestScrubImage(at seconds: Double, periodic: Bool = false, current: @escaping () -> Bool, completion: @escaping (NSImage) -> Void) {
        if current() {
            if periodic { self.periodic.append(seconds) }
            request = completion
        }
    }
}
struct TrickplayCaptureSource: Equatable {
    var engine = 1
    var mountGeneration = 0
    var loadToken = UUID()
}
struct FixtureViewer: Equatable {
    struct Stamp: Equatable { var stamp = "user" }
    var viewer = Stamp()
    var accountPreviewNamespace: String?
}
struct HostedScrubClaim: Equatable {
    var source: TrickplayCaptureSource
    let preview: HostedScrubPreview
    let localKey: String
    var grantID: UUID
}
@MainActor final class HostedPreviewConsent {
    static let shared = HostedPreviewConsent()
    @Published var grant: UUID? = UUID()
}
struct SeekPreviewVisit: Equatable {
    struct Owner: Equatable {
        var viewer = FixtureViewer()
        var source = TrickplayCaptureSource()
        var session = "watch"
        var episodeGeneration = 0
        var sourceGeneration = 0
    }
    var window: SeekPreviewWindow
    var owner = Owner()
    var edition: HostedScrubPreview.Edition?
    var localFile: String?
    var options = SeekPreviewOptions(delay: .instant)
    var accountMedia: String?
    var isEpisode = true
}
extension SeekPreviewOptions {
    var delayMilliseconds: Int { delay.milliseconds(tv: true) }
}
@MainActor final class PreviewHarness {
    static var localFrameCache: LocalTrickplayFrameCache!
    var image: ScrubImage?
    var previewState: PreviewState = .hidden
    var localCacheKey: String? { didSet { scopedFrameKey = localCacheKey } }
    var hostedAttempts = 0
    var options = SeekPreviewOptions(delay: .instant)
    var captureDurations = TrickplayCaptureDurationEvidence<TrickplayCaptureSource>()
    var viewer = FixtureViewer()
    var enabled = true
    var visit: SeekPreviewVisit?
    var captureCurrent: (() -> Bool)?
    var captureBudget = SeekPreviewBudget()
    var captureInterval: Double { 10 }
    var currentKey: String? { scopedFrameKey }
    var sessionFrames = [Int]()
    var durableCaptureSet: SeekPreviewVisit.Owner?
    func cancelDurableCaptureSet() {}
    var fetching: Bool { hostedTask != nil }
    var savedPreviewTask: Task<Void, Never>?
    var savedFrameToken: Int?
    var communityEpisode: Int? = 1
    var coveringTile: ScrubImage?
    func receiveCoveringTile(_ frame: ScrubImage) {
        coveringTile = frame
        refreshAfterSavedPreviewHit()
    }
${section('    private var rendererFrameToken:', '    private var activeScrubTime:')}
    var canReadSavedPreviews: Bool { coveringTile != nil }
    func savedPreviewCovers(_ time: Double, visit: SeekPreviewVisit) -> Bool { coveringTile != nil }
    func displaySavedPreview(at time: Double) -> Bool {
        guard let coveringTile else { return false }
        image = coveringTile
        savedFrameToken = showToken
        previewState = .ready
        return true
    }
    func displayNearbySavedPreview(at time: Double) -> Bool { false }
    var activeScrubTime: Double?
    var showToken = 0
    var pendingLocalReadToken: Int?
    var pendingLocalReadLease: TrickplayLocalReadLease?
    init(cache: LocalTrickplayFrameCache, key: String) {
        Self.localFrameCache = cache; localCacheKey = key; scopedFrameKey = key
    }
    func readAliases(_ keys: [String]) { alternateFrameKeys = keys }
${accept}
${observe}
${hostedRequest}
${fakeTransport}
${hostedCrop}
${cancel}
${isolatedFallback}
${show}
}
// No cloud requests in this fixture. The real selection branch is compiled, with local reuse exercised.
enum CommunityTrickplay {
    static let isEnabled = true
    // Durable export is disabled in this preview-only fixture; retain the production call signature.
    static func contentKey(imdbId: String, season: Int?, episode: Int?, duration: Double) -> String? { nil }
}
enum PreviewState { case hidden, loading, ready, unavailable }
`;
fs.writeFileSync(path.join(dir,'cache.swift'),
  'import Foundation\nimport AppKit\nimport Combine\nimport CryptoKit\nimport os\ntypealias ScrubImage = NSImage\n' + byteFloor + imageHelpers + '\n' + cache + harness);
const binary = path.join(dir,'run');
const compile = spawnSync('xcrun',['swiftc','-swift-version','6','-strict-concurrency=complete',
  '-warnings-as-errors','-num-threads','1','-j','1','-D','VORTX_AETHER_ENGINE','-D','TRICKPLAY_E2E_POLICY_TESTING','-parse-as-library','-o',binary,
  path.join(root,'app/SourcesShared/SeekPreviewTuning.swift'),
  path.join(root,'app/SourcesShared/HostedScrubPreview.swift'),
  path.join(root,'app/SourcesShared/TrickplayUploadPolicy.swift'),
  path.join(root,'app/SourcesShared/CommunityTrickplay.swift'),path.join(dir,'cache.swift'),
  path.join(root,'app/Tests/TrickplayLocalReadCancellationTests.swift')],
  {encoding:'utf8',timeout:45000,env:{...process.env,SWIFTPM_MAXIMUM_CONCURRENT_OPERATIONS:'1'}});
if(compile.status!==0){process.stderr.write(compile.stdout??'');process.stderr.write(compile.stderr??String(compile.error));process.exit(compile.status??1);}
const result = spawnSync(binary,[dir],{encoding:'utf8',timeout:10000});
process.stdout.write(result.stdout??'');process.stderr.write(result.stderr??'');
console.log('Disposable actual-cache fixtures: '+dir);
process.exit(result.status??1);
