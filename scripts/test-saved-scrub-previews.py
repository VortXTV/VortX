#!/usr/bin/env python3
"""Offline Swift 6 integration test for saved scrub previews on macOS.

Run with python3 scripts/test-saved-scrub-previews.py. The optional first
argument points to the app checkout when the script is outside scripts/.
No app, user settings, network transport or account credentials are loaded.
"""

import os
from pathlib import Path
import subprocess
import sys
import tempfile


def cut(source, first, stop):
    start = source.index(first)
    return source[start:source.index(stop, start + len(first))]


def method(source, signature):
    return cut(source, signature, "\n    }") + "\n    }\n"


root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
shared = root / "app/SourcesShared"
community = (shared / "CommunityTrickplay.swift").read_text()
thumbnails = (shared / "ScrubThumbnails.swift").read_text()
player = (root / "app/Sources/Player/PlayerVideoTuning.swift").read_text()
metadata = (shared / "StremioAccount.swift").read_text()

# Compile the real fetch stages, bounds, image decoder and VTT parser.
# Only the byte transport, configuration, signing and IMDb cache are fakes.
worker = (
    r'''
import Foundation
import AppKit
import os
import CryptoKit
typealias ScrubImage = NSImage
enum VortXEdgeAuth {
    static func sign(_ req: inout URLRequest) { req.setValue("synthetic", forHTTPHeaderField: "TestFlag") }
}
enum CommunityTrickplay {
    static var isEnabled: Bool { Flags.shared.withLock { $0.enabled } }
    static var baseURL: String { Flags.shared.withLock { $0.endpoint } }
    static func cachedIMDbID(for rawId: String) -> String? { nil }
'''
    + method(community, "    static func durationBucket(")
    + method(community, "    static func contentKey(")
    + cut(community, "    struct Sheet: Sendable {", "    private final class ReadbackRedirectGuard")
    + r'''

    private static func request(_ request: URLRequest, maximumBytes: Int,
                                until deadline: ContinuousClock.Instant,
                                rejectRedirects: Bool = false) async -> FetchStatus {
        if Task.isCancelled { return .cancelled }
        let synthetic = await FakeNet.shared.obtain(request, rejecting: rejectRedirects)
        guard !Task.isCancelled else { return .cancelled }
        guard let synthetic else { return .unavailable }
        guard synthetic.0.count <= maximumBytes else { return .unavailable }
        return .response(data: synthetic.0, statusCode: synthetic.1)
    }
'''
    + cut(community, "    private static func race(", "    struct CapturedFrame: Sendable")
    + "\n}\n"
)

# Exercise the saved-preview store and logical-load transitions without
# mounting a player, opening disk frames or making a contribution.
store = (
    r'''
import Foundation
import AppKit
import CryptoKit
enum VXProbe {
    static func log(_ name: String, _ text: String) {}
}
enum VXProbeRedaction {
    static func identityToken(_ value: String?) -> String { "mock" }
}
struct TrickplayCaptureSource: Equatable, Sendable {
    var engine: Int = 8
    var mountGeneration: UInt64 = 1
    var loadToken = UUID()
}
struct SeekPreviewViewer: Equatable, Sendable {
    var viewer = Stamp()
    struct Stamp: Equatable, Sendable { var stamp = "stamp1" }
    @MainActor static var active: SeekPreviewViewer? = SeekPreviewViewer()
    @MainActor static func current() -> Self? { active }
}
struct Edition: Equatable { let localFingerprint: String }
struct SeekPreviewVisit: Equatable {
    var owner: PlayerVideoVisit
    var window: SeekPreviewWindow
    var edition: Edition?
    let options = SeekPreviewOptions()
}
'''
    + cut(player, "struct PlayerVideoVisit: Equatable {", "struct SeekPreviewVisit: Equatable")
    + cut(metadata, "struct PlaybackMeta: Hashable {", "    var usesSeriesLifecycle: Bool")
    + "}\n"
    + cut(thumbnails, "extension PlaybackMeta {", "extension CoreStream {")
    + r'''

enum PreviewState { case hidden, loading, ready, unavailable }
@MainActor final class ConnectivityMonitor {
    static let shared = ConnectivityMonitor()
    struct Network { var saving = false }
    var networkUse = Network()
}
@MainActor final class Store {
    var viewer = SeekPreviewViewer.current()
    var options = SeekPreviewOptions()
    var enabled: Bool { viewer != nil && options.density != .off }
    var localCacheKey: String?
    var visit: SeekPreviewVisit?
    var image: ScrubImage?
    var previewState: PreviewState = .hidden
    var activeScrubTime: Double?
    var pendingLocalReadToken: Int?
    var showToken = 0
    var hostedTask: Task<Void, Never>?
    var previewWindow: SeekPreviewWindow?
    var previewCurrent: (@MainActor () -> Bool)?
    var captureDurations = TrickplayCaptureDurationEvidence<TrickplayCaptureSource>()
    var scopedFrameKey: String?
    var captureCurrent: (() -> Bool)?
    var hostedAttempts = 0
    var sessionFrames = [Int]()
    var target: SeekPreviewVisit?
    var communityKey: String?, communityImdb: String?, communitySeason: Int?, communityEpisode: Int?
    var communityDurationBucket = 0
    var hasRealDuration = false
    var uploadPolicy = TrickplayUploadPolicy()
    func maybeUploadProgressively() {}
    func cancelDurableCaptureSet() {}
    func retireHostedPreview() {}
    func cancelPendingLocalRead() {}
    func clear() { showToken += 1; image = nil; activeScrubTime = nil; previewState = .hidden }
    func prime(_ meta: PlaybackMeta, _ v: SeekPreviewVisit, real: Bool = true) {
        localCacheKey = "v:\(meta.libraryId):\(meta.videoId)"
        if real { captureDurations.observe(v.window.duration, source: v.owner.source) }
        configureCommunity(imdbId: meta.libraryId, season: meta.season, episode: meta.episode, duration: v.window.duration, isRealDuration: real)
        target = v
    }
    func run(_ meta: PlaybackMeta, _ v: SeekPreviewVisit) {
        prepareSavedPreviews(metadata: meta, visit: v){ [weak self] in self?.target }
    }
    func move(_ v: SeekPreviewVisit, to t: Double) -> Bool {
        guard accept(v, time: t) else { return false }
        clear()
        activeScrubTime = t
        previewWindow = v.window
        previewCurrent = { [weak self] in self?.target == v }
        previewState = previewStateForRemoteState()
        return displaySavedPreview(at: t)
    }
    var fetching: Bool { savedPreviewTask != nil }
    var hasFrames: Bool { savedFrames != nil }
    func shouldSkipCapture(_ t: Double, _ v: SeekPreviewVisit) -> Bool { savedPreviewCovers(t, visit: v) }
'''
    + cut(thumbnails, "    private struct SavedVisit:", "    private var activeScrubTime:")
    + cut(thumbnails, "    func configureCommunity(imdbId ", "    private var showToken =")
    + cut(thumbnails, "    private func accept(_ next:", "    func beginCapture(")
    + cut(thumbnails, "    func visibleImage(at time:", "    func clear()")
    + method(thumbnails, "    private func previewStateForRemoteState()")
    + "}\n"
)

network = r'''
import AppKit
import Foundation
import os
struct Flags: Sendable {
    var enabled = true
    var endpoint = "https://worker.invalid"
    static let shared = OSAllocatedUnfairLock(initialState: Flags())
}
actor FakeNet {
    static let shared = FakeNet()
    var operations = [String]()
    var kind = "good"
    private var gate: CheckedContinuation<Void, Never>?
    func reset(_ kind: String = "good") {
        precondition(gate == nil)
        self.kind = kind
        operations = []
    }
    func waiting() -> Bool { gate != nil }
    func release() {
        let continuation = gate
        gate = nil
        continuation?.resume()
    }
    func count() -> Int { operations.count }
    func obtain(_ req: URLRequest, rejecting: Bool) async -> (Data, Int)? {
        guard let url = req.url, url.scheme == "https", url.host == "worker.invalid", rejecting,
              req.value(forHTTPHeaderField: "TestFlag") == "synthetic" else {
            operations.append("unpermitted"); return nil
        }
        let tag = kind
        if url.path.hasPrefix("/tp/") {
            operations.append("metadata")
            if tag == "held" {
                await withCheckedContinuation { gate = $0 }
            }
            if tag == "404" { return (Data(), 404) }
            let s = tag == "badSprite" ? "other.invalid" : "worker.invalid"
            let v = tag == "badIndex" ? "other.invalid" : "worker.invalid"
            var json: [String: Any] = [
                "sprite":"https://\(s)/r2/sprites/demo.jpg",
                "vtt":"https://\(v)/r2/vtt/demo.vtt",
                "tile_w":16, "tile_h":8, "frame_count":2, "cols":2, "interval_s":10
            ]
            if tag == "noIndex" { json.removeValue(forKey: "vtt") }
            return (try! JSONSerialization.data(withJSONObject: json), 200)
        }
        if url.path.hasPrefix("/r2/sprites/") {
            operations.append("sprite")
            let ctxt = CGContext(data: nil, width: 32, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctxt.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctxt.fill(.init(x: 0, y: 0, width: 16, height: 8))
            ctxt.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctxt.fill(.init(x: 16, y: 0, width: 16, height: 8))
            let d = NSMutableData()
            let dest = CGImageDestinationCreateWithData(d, "public.jpeg" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, ctxt.makeImage()!, nil)
            precondition(CGImageDestinationFinalize(dest))
            return (d as Data, 200)
        }
        if url.path.hasPrefix("/r2/vtt/") {
            operations.append("vtt")
            var text = TrickplayTimeline.makeVTT(captureTimes: [12.0, 82], nominalInterval: 10, cols: 2, tileW: 16, tileH: 8)!
            if tag == "malformed" { text = "not a vtt" }
            if tag == "gap" { text = text.replacingOccurrences(of: "00:00:22.000", with: "00:01:10.000") }
            return (Data(text.utf8), 200)
        }
        operations.append("unexpected"); return nil
    }
}
'''

checks = r'''
import Foundation
@main enum Probe {
    @MainActor static var passes = 0
    @MainActor static func check(_ result: Bool, _ label: String) {
        guard result else { print("FAIL", label); exit(1) }
        passes += 1
    }
    @MainActor static func awaitMetadata() async {
        for _ in 0..<1_000 {
            if await FakeNet.shared.waiting() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        check(false, "metadata callback deadline")
    }
    @MainActor static func settle(_ s: Store) async {
        for _ in 0..<200 {
            if !s.fetching { return }
            try? await Task.sleep(for: .milliseconds(6))
        }
        check(false, "fetch should have settled")
    }
    @MainActor static func main() async {
        let net = FakeNet.shared
        let m = PlaybackMeta(libraryId: "tt1000021", videoId: "tt1000021:1:1", type: "series", name: "Synthetic", poster: nil, season: 1, episode: 1)
        let o = PlayerVideoVisit(viewer: SeekPreviewViewer.current()!, source: .init(), session: "first", sourceGeneration: 1, episodeGeneration: 1)
        let v = SeekPreviewVisit(owner: o, window: .init(duration: 100, pending: false, protected: []), edition: nil)
        await net.reset("held")
        let s = Store()
        s.prime(m, v)
        s.run(m, v)
        for _ in 0..<100 { s.run(m, v) }
        _ = s.move(v, to: 86)
        await awaitMetadata()
        _ = s.move(v, to: 16)
        await net.release()
        await settle(s)
        check(await net.count() == 3 && s.hasFrames, "one initial metadata request plus bounded sprite and VTT for 101 callers")
        check(s.visibleImage(at: 16)?.size.width == 16 && s.previewState == .ready && s.visibleImage(at: 86) == nil, "late hit updates current target")
        check(s.move(v, to: 12) && !s.move(v, to: 11.999) && !s.move(v, to: 22) && !s.move(v, to: 73) && s.move(v, to: 86), "published half-open cue only")
        check(s.shouldSkipCapture(16, v) && !s.shouldSkipCapture(75, v), "skip duplicate capture only at covered cue")
        var credits = v; credits.window = .init(duration: 100, pending: false, protected: [15..<19])
        check(!s.shouldSkipCapture(13, credits) && s.shouldSkipCapture(83, credits), "a cue crossing protected credits is denied without affecting another cue")
        var hidden = v; hidden.window = .init(duration: 100, pending: false, protected: [97..<98], hasHiddenScenes: true)
        check(!s.shouldSkipCapture(16, hidden), "hidden scenes suppress approximate content everywhere")
        _ = s.move(v, to: 14)
        Flags.shared.withLock { $0.enabled = false }
        check(s.visibleImage(at: 14) == nil && !s.shouldSkipCapture(14, v), "consent revoke blocks existing frame and capture suppression")
        Flags.shared.withLock { $0.enabled = true }
        let k = s.scopedFrameKey
        func remount(_ source: TrickplayCaptureSource) -> SeekPreviewVisit {
            var next = v; next.owner = PlayerVideoVisit(viewer: o.viewer, source: source, session: o.session, sourceGeneration: o.sourceGeneration, episodeGeneration: o.episodeGeneration)
            return next
        }
        var src = o.source; src.mountGeneration = 2; var next = remount(src)
        s.prime(m, next); _ = s.move(next, to: 16)
        check(k != nil && k == s.scopedFrameKey, "same logical AV seek keeps local frame key")
        src.loadToken = UUID(); next = remount(src)
        s.prime(m, next); _ = s.move(next, to: 16)
        check(k != s.scopedFrameKey, "new logical source retires unidentified key")
        s.retireSavedPreviews()
        check(s.visibleImage(at: 16) == nil, "retirement clears shared frame")
        for disallow in ["profile", "latest", "disabled", "hidden", "provisional", "mapping", "duration", "badVideo", "badSeason", "pending"] {
            await net.reset()
            let test = Store()
            var a = v
            var meta = m
            if disallow == "mapping" { meta = .init(libraryId: "tmdb:55", videoId: "tmdb:55:1:1", type: "series", name: "Synthetic", poster: nil, season: 1, episode: 1) }
            if disallow == "badVideo" { meta = .init(libraryId: m.libraryId, videoId: "other:1:1", type: "series", name: "Synthetic", poster: nil, season: 1, episode: 1) }
            if disallow == "badSeason" { meta = .init(libraryId: m.libraryId, videoId: "tt1000021:1:1", type: "series", name: "Synthetic", poster: nil, season: 2, episode: 1) }
            if disallow == "pending" { a.window = .init(duration: 100, pending: true, protected: []) }
            if disallow == "hidden" { a = hidden }
            test.prime(meta, a, real: disallow != "provisional")
            if disallow == "profile" { test.viewer = .init(viewer: .init(stamp: "other")) }
            if disallow == "latest" { test.target = nil }
            if disallow == "duration" { test.captureDurations.observe(101, source: a.owner.source) }
            if disallow == "disabled" { Flags.shared.withLock { $0.enabled = false } }
            test.run(meta, a)
            await settle(test)
            let count = await net.count()
            check(count == 0 && !test.hasFrames, "deny before network \(disallow) calls=\(count)")
            Flags.shared.withLock { $0.enabled = true }
        }
        for kind in ["badSprite", "badIndex", "404", "noIndex", "malformed", "gap"] {
            await net.reset(kind)
            let t = Store(); t.prime(m, v); t.run(m, v); await settle(t)
            if kind == "gap" {
                check(t.move(v, to: 42) && !t.move(v, to: 42.1), "30-second approximate frame limit")
            } else {
                let count = await net.count()
                check(!t.hasFrames && count == (kind == "malformed" ? 3 : 1), "reject \(kind) calls=\(count)")
                t.run(m, v)
                check(!t.fetching, "no instant retry \(kind)")
            }
        }
        for mode in ["disable", "retire", "viewer", "saving", "exit", "endpoint", "hidden", "owner", "duration"] {
            await net.reset("held")
            let t = Store(); t.prime(m, v); t.run(m, v)
            await awaitMetadata()
            switch mode {
            case "disable": Flags.shared.withLock { $0.enabled = false }
            case "retire": t.retireSavedPreviews()
            case "viewer": SeekPreviewViewer.active = .init(viewer: .init(stamp: "other"))
            case "saving": ConnectivityMonitor.shared.networkUse.saving = true
            case "exit": t.target = nil
            case "endpoint": Flags.shared.withLock { $0.endpoint = "https://different.invalid" }
            case "hidden": t.target = hidden
            case "owner": t.target = next
            case "duration": t.captureDurations.observe(99, source: v.owner.source)
            default: break
            }
            await net.release()
            await settle(t)
            let count = await net.count()
            check(!t.hasFrames && count == 1, "change after metadata should skip assets \(mode) calls=\(count)")
            Flags.shared.withLock { $0 = Flags() }; SeekPreviewViewer.active = .init(); ConnectivityMonitor.shared.networkUse.saving = false
        }
        print("PASS saved scrub previews", passes, "checks with offline fixtures")
    }
}
'''

# Keep fixture and modules in one disposable output directory. Build only
# the Foundation policies from the full app. The second half of that file
# contains the real networking and is disabled by the policy-test flag.
output = Path(os.environ.get("TRICKPLAY_TEST_OUTPUT", root / "app/build"))
output.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(prefix="saved-preview-", dir=output) as temp:
    folder = Path(temp).resolve()
    generated = []
    for name, body in [("Worker", worker), ("Store", store), ("Network", network), ("Check", checks)]:
        # Fail closed if the extraction boundary ever starts including live services.
        if any(reference in body for reference in ("URLSession", "UserDefaults", "Data(contentsOf:")):
            raise RuntimeError(f"{name} fixture captured a live service")
        path = folder / (name + ".swift")
        path.write_text(body)
        generated.append(path)
    binary = folder / "previews"
    env = {**os.environ, "TMPDIR": str(folder)}
    subprocess.run([
        "xcrun", "swiftc", "-swift-version", "6", "-strict-concurrency=complete",
        "-warnings-as-errors", "-num-threads", "1", "-j", "1",
        "-D", "TRICKPLAY_E2E_POLICY_TESTING", "-parse-as-library",
        "-module-cache-path", folder / "modules",
        shared / "SeekPreviewTuning.swift", shared / "TrickplayUploadPolicy.swift",
        shared / "CommunityTrickplay.swift", *generated, "-o", binary,
    ], check=True, env=env, timeout=90)
    subprocess.run([binary], check=True, env=env, timeout=20)
