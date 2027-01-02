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
    var accountPreviewNamespace: String?
    struct Stamp: Equatable, Sendable { var stamp = "stamp1" }
    @MainActor static var active: SeekPreviewViewer? = SeekPreviewViewer()
    @MainActor static func current() -> Self? { active }
}
struct DebridPlaybackRef {
    enum Service: String { case provider }
    var service = Service.provider
    var url: URL
    var infoHash = String(repeating: "a", count: 40)
    var installedServiceID: UUID?
    var torrentId: Int? = 18
    var fileId: Int? = 4
    var usenetRoute: Int?, nativeUsenetLease: Int?
}
struct CoreStream {
    struct Hints {
        var filename: String? = "series.episode.mkv"
        var videoSize: Int64? = 123
        var proxyHeaders: Int?
    }
    var url: String?
    var behaviorHints: Hints? = .init()
    var indicatesLive = false
    var mediaServerLinkedFile: Bool?
    var vortxProvider: Int?, archive: Int?, mediaServerPlaybackURL: Int?, mediaServerSelectionID: Int?
    var communityPlaybackGrant: Int?, ytId: Int?, externalUrl: Int?, infoHash: Int?, fileIdx: Int?
    var nzbUrl: Int?, nzbUrls: Int?, servers: Int?
}
struct Edition: Equatable { let localFingerprint: String }
struct SeekPreviewVisit: Equatable {
    var owner: PlayerVideoVisit
    var window: SeekPreviewWindow
    var edition: Edition?
    var localFile: String? = nil
    var accountMedia: String?
    var isEpisode = true
    let options = SeekPreviewOptions()
}
'''
    + "extension SeekPreviewOptions {\n" + method(player, "    var delayMilliseconds: Int {") + "}\n"
    + cut(player, "struct PlayerVideoVisit: Equatable {", "struct SeekPreviewVisit: Equatable")
    + cut(metadata, "struct PlaybackMeta: Hashable {", "    var usesSeriesLifecycle: Bool")
    + "}\n"
    + cut(thumbnails, "extension PlaybackMeta {", "    /// Match the actual selection")
    + "}\n"
    + r'''

enum PreviewState { case hidden, loading, ready, unavailable }
@MainActor final class ConnectivityMonitor {
    static let shared = ConnectivityMonitor()
    struct Network { var saving = false }
    var networkUse = Network()
}
@MainActor enum FixtureClock { static var now = 100.0 }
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
    private let delayGate = SeekPreviewDebounce()
    struct EmptyLocalCache {
        func exactMemoryImage(for key: String, time: Double) -> ScrubImage? { nil }
        func placeholder(for keys: [String], time: Double, allowed: Range<Int>) -> ScrubImage? { nil }
    }
    private static let localFrameCache = EmptyLocalCache()
    func show(time: Double) {
        if !displaySavedPreview(at: time) { _ = displayNearbySavedPreview(at: time) }
    }
    var hostedFrameToken: Int?
    var hostedTask: Task<Void, Never>?
    var previewWindow: SeekPreviewWindow?
    var previewCurrent: (@MainActor () -> Bool)?
    var captureDurations = TrickplayCaptureDurationEvidence<TrickplayCaptureSource>()
    var scopedFrameKey: String?
    var alternateFrameKeys: [String] = []
    var captureCurrent: (() -> Bool)?
    var hostedAttempts = 0
    var displayDurationAnchor: Double?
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
        guard accept(v, time: t, display: true) else { return false }
        clear()
        activeScrubTime = t
        previewWindow = v.window
        previewCurrent = { [weak self] in self?.target == v }
        previewState = previewStateForRemoteState()
        return displaySavedPreview(at: t)
    }
    func acceptsCapture(_ v: SeekPreviewVisit) -> Bool { accept(v, time: 16) }
    var fetching: Bool { savedPreviewTask != nil }
    var hasFrames: Bool { savedFrames != nil }
    var foundBucket: Int? { savedFrames?.readBucket }
    func nearby(_ v: SeekPreviewVisit, at t: Double) -> Bool {
        savedFrames?.nearbyCrop(at: t, in: v.window, episode: communityEpisode != nil) != nil
    }
    var uploadedForCurrentKey: Bool { communityExistingFrameCount > 0 }
    func shouldSkipCapture(_ t: Double, _ v: SeekPreviewVisit) -> Bool { savedPreviewCovers(t, visit: v) }
'''
    + cut(thumbnails, "    private struct SavedVisit:", "    private var activeScrubTime:").replace(
        "ProcessInfo.processInfo.systemUptime", "FixtureClock.now")
    + cut(thumbnails, "    func configureCommunity(imdbId ", "    private var showToken =")
    + cut(thumbnails, "    private func accept(_ next:", "    func beginCapture(")
    + method(thumbnails, "    func requestPreview(at time:")
    + method(thumbnails, "    private func readableFrameKeys(")
    + method(thumbnails, "    private func displayReadyPreview(")
    + method(thumbnails, "    private func resetPosition(")
    + cut(thumbnails, "    func schedulePreview(time:", "    func clear()")
    + method(thumbnails, "    private func previewStateForRemoteState()")
    + "}\n"
    + cut(thumbnails, "private enum LocalTrickplayFramePolicy {", "\n}") + "\n}\n"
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
    var buckets = [String]()
    var kind = "good"
    var available: [String: Int] = [:]
    func supply(_ candidates: [String: Int]) { available = candidates }
    private var gate: CheckedContinuation<Void, Never>?
    func reset(_ kind: String = "good") {
        precondition(gate == nil)
        self.kind = kind
        available = [:]
        operations = []
        buckets = []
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
            buckets.append(url.lastPathComponent)
            if tag == "held" || (tag == "heldMiss" && buckets.count == 1) {
                await withCheckedContinuation { gate = $0 }
                if tag == "heldMiss" { return (Data(), 503) }
            }
            if tag == "404" { return (Data(), 404) }
            if tag == "limited" { return (Data(), 429) }
            if tag == "near" || tag == "nearTail" {
                guard let wait = available[url.lastPathComponent] else { return (Data(), 404) }
                if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
            }
            let s = tag == "badSprite" ? "other.invalid" : "worker.invalid"
            let v = tag == "badIndex" ? "other.invalid" : "worker.invalid"
            var json: [String: Any] = [
                "sprite":"https://\(s)/r2/sprites/demo.jpg",
                "vtt":"https://\(v)/r2/vtt/demo.vtt",
                "tile_w":16, "tile_h":8, "frame_count":2, "cols":2, "interval_s":10
            ]
            if tag == "episode" {
                json["frame_count"] = 71
                json["cols"] = 10
            }
            if tag == "noIndex" { json.removeValue(forKey: "vtt") }
            return (try! JSONSerialization.data(withJSONObject: json), 200)
        }
        if url.path.hasPrefix("/r2/sprites/") {
            operations.append("sprite")
            let ctxt = CGContext(data: nil, width: tag == "episode" ? 160 : 32, height: tag == "episode" ? 64 : 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctxt.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            ctxt.fill(.init(x: 0, y: 0, width: 16, height: 8))
            ctxt.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctxt.fill(.init(x: 16, y: 0, width: 16, height: 8))
            if tag == "episode" {
                for i in 0..<71 {
                    ctxt.setFillColor(red: CGFloat(i) / 70, green: 0.25, blue: 0.5, alpha: 1)
                    ctxt.fill(.init(x: i % 10 * 16, y: 56 - i / 10 * 8, width: 16, height: 8))
                }
            }
            let d = NSMutableData()
            let dest = CGImageDestinationCreateWithData(d, "public.jpeg" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, ctxt.makeImage()!, nil)
            precondition(CGImageDestinationFinalize(dest))
            return (d as Data, 200)
        }
        if url.path.hasPrefix("/r2/vtt/") {
            operations.append("vtt")
            var text = TrickplayTimeline.makeVTT(captureTimes: [12.0, 82], nominalInterval: 10, cols: 2, tileW: 16, tileH: 8)!
            if tag == "episode" {
                let times = (0..<71).map { Double($0) * 41 + 12 }
                text = TrickplayTimeline.makeVTT(captureTimes: times, nominalInterval: 10, cols: 10, tileW: 16, tileH: 8)!
            }
            if tag == "nearTail" {
                text = TrickplayTimeline.makeVTT(captureTimes: [12, 3270], nominalInterval: 10, cols: 2, tileW: 16, tileH: 8)!
            }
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
    @MainActor static func verifyFileEvidence() {
        let a = URL(string: "https://media.invalid/s1.mkv?fixture=1")!
        let b = URL(string: "https://media.invalid/s1.mkv?fixture=2")!
        let token = Data(repeating: 1, count: 32).base64EncodedString()
        func direct(_ item: CoreStream, _ url: URL, _ install: String? = nil) -> String? {
            CoreStream.localPreviewFile(stream: item, playing: url, installation: install, debrid: nil)
        }
        var stream = CoreStream(url: a.absoluteString)
        let expected = direct(stream, a, token)
        check(expected != nil && expected?.contains("fixture") == false, "exact direct file is opaque")
        check(direct(stream, a) == nil && direct(stream, b, token) == nil, "require selected mount and installation")
        stream.url = b.absoluteString
        check(direct(stream, b, token) != expected, "never strip a URL selector")
        stream.url = a.absoluteString
        stream.behaviorHints?.videoSize = 456
        check(direct(stream, a, token) != expected, "size helps distinguish files behind a reused URL")
        stream.behaviorHints?.videoSize = nil
        check(direct(stream, a, token) == nil, "a file name alone is ambiguous")
        for raw in ["https://media.invalid/show.m3u8", "https://media.invalid/video.mpd",
                    "https://name@media.invalid/video.mp4", "file:///movie.mp4"] {
            check(direct(CoreStream(url: raw), URL(string: raw)!, token) == nil, "exclude ambiguous or credentialed mounts")
        }
        var ref = DebridPlaybackRef(url: a)
        func resolved(_ url: URL) -> String? {
            CoreStream.localPreviewFile(stream: nil, playing: url, installation: nil, debrid: ref)
        }
        let first = resolved(a)
        check(first != nil && resolved(b) == nil, "provider proof requires actual mounted link")
        ref.url = b
        check(resolved(b) == first, "verified provider file survives a fresh signed URL")
        ref.fileId = 8
        check(resolved(b) != first, "provider selection is file-specific")
        ref.fileId = nil
        check(resolved(b) == nil, "pack hash is insufficient")
        ref.fileId = 4
        ref.usenetRoute = 3
        check(resolved(b) == nil, "do not substitute a torrent identity for a Usenet route")
    }
    @MainActor static func main() async {
        verifyFileEvidence()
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
        s.image = ScrubImage(size: CGSize(width: 2, height: 2))
        await net.release()
        await settle(s)
        check(await net.count() == 3 && s.hasFrames, "one initial metadata request plus bounded sprite and VTT for 101 callers")
        check(s.visibleImage(at: 16)?.size.width == 16 && s.previewState == .ready && s.visibleImage(at: 86) == nil, "a late covering tile replaces the approximate picture for the current target")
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
        let firstMount = Store()
        var first = v
        first.edition = Edition(localFingerprint: "confirmed file")
        first.window = .init(duration: 3689.518, pending: false, protected: [])
        firstMount.prime(m, first)
        _ = firstMount.move(first, to: 19)
        let secondMount = Store()
        var second = next
        second.edition = first.edition
        second.window = .init(duration: 3689.519, pending: false, protected: [])
        secondMount.prime(m, second)
        _ = secondMount.move(second, to: 29)
        check(firstMount.scopedFrameKey != nil && firstMount.scopedFrameKey == secondMount.scopedFrameKey,
              "confirmed file has one whole-second cache across renderers reporting 3689.518 and 3689.519")
        first.edition = nil
        second.edition = nil
        first.localFile = "exact-provider-file"
        second.localFile = first.localFile
        _ = firstMount.move(first, to: 20)
        _ = secondMount.move(second, to: 31)
        check(firstMount.scopedFrameKey != nil && firstMount.scopedFrameKey == secondMount.scopedFrameKey,
              "confirmed provider selection can share a local frame independently of hosted consent")
        second.localFile = "changed-file"
        _ = secondMount.move(second, to: 31)
        check(firstMount.scopedFrameKey != secondMount.scopedFrameKey, "new physical file invalidates local alias")
        s.retireSavedPreviews()
        check(s.visibleImage(at: 16) == nil, "retirement clears shared frame")
        func timed(_ seconds: Double) -> SeekPreviewVisit {
            var changed = v
            changed.window = .init(duration: seconds, pending: false, protected: [])
            return changed
        }
        // Replay a sparse sheet on a 49-minute title through the real debounced
        // display path. All players share this store. Only the engine ID changes.
        for engine in 0..<3 {
            await net.reset("episode")
            var episode = timed(2959.79)
            var src = o.source
            src.engine = engine
            episode.owner = remount(src).owner
            let t = Store()
            t.prime(m, episode)
            t.run(m, episode)
            await settle(t)
            check(t.hasFrames, "71-frame sheet admitted")
            for i in 0..<71 {
                let seconds = Double(i) * 41 + 14
                t.requestPreview(at: seconds, visit: episode, current: { [episode] in episode }) {
                    fatalError("a warm frame triggered a second lookup")
                }
                check(t.visibleImage(at: seconds)?.size.width == 16 && t.previewState == .ready &&
                      t.visibleImage(at: seconds - 41) == nil, "the selected frame is visible immediately")
                check(t.shouldSkipCapture(seconds, episode), "the renderer skips already saved positions")
            }
            for seconds in [11.9, 30, 42, 51, 52.99] {
                t.requestPreview(at: seconds, visit: episode, current: { [episode] in episode }) {}
                check(t.visibleImage(at: seconds)?.size.width == 16, "nearby tile in a sparse gap appears while moving")
                check(!t.shouldSkipCapture(seconds, episode), "an approximation never suppresses an actual capture")
            }
            var blocked = episode
            blocked.window = .init(duration: episode.window.duration, pending: false, protected: [26..<49])
            t.requestPreview(at: 23, visit: blocked, current: { [blocked] in blocked }) {}
            check(t.visibleImage(at: 23) != nil, "a preceding permitted cue remains available")
            t.requestPreview(at: 50, visit: blocked, current: { [blocked] in blocked }) {}
            check(t.visibleImage(at: 50) == nil, "never approximate next to a boundary within capture tolerance")
            blocked.window = .init(duration: episode.window.duration, pending: false, protected: [25..<26], hasHiddenScenes: true)
            t.requestPreview(at: 31, visit: blocked, current: { [blocked] in blocked }) {}
            check(t.visibleImage(at: 31) == nil, "a hidden scene excludes approximate shared tiles")
            check(!t.shouldSkipCapture(30, episode), "an actual hole still allows local capture")
            let captured = episode
            var oldHandler: SeekPreviewVisit? = captured
            t.requestPreview(at: 14, visit: captured, current: { oldHandler }) {}
            oldHandler = nil
            check(t.visibleImage(at: 14) == nil, "an expired handler cannot publish an async result")
            check(t.visibleImage(at: 14, for: captured)?.size.width == 16,
                  "the live SwiftUI render can draw its own admitted tile despite a stale callback")
            check(t.visibleImage(at: 15, for: captured) == nil &&
                  t.visibleImage(at: 14, for: nil) == nil &&
                  t.visibleImage(at: 14, for: blocked) == nil, "never render for an old target, scene or missing viewer")
            for change in 0..<6 {
                var other = captured
                switch change {
                case 0...2:
                    let live = captured.owner
                    other.owner = PlayerVideoVisit(
                        viewer: change == 2 ? .init(viewer: .init(stamp: "different")) : live.viewer,
                        source: live.source, session: live.session,
                        sourceGeneration: live.sourceGeneration + (change == 1 ? 1 : 0),
                        episodeGeneration: live.episodeGeneration + (change == 0 ? 1 : 0))
                case 3: other.localFile = "different"
                case 4: other.window = .init(duration: 3111, pending: false, protected: [])
                default: other.edition = .init(localFingerprint: "other-edition")
                }
                check(t.visibleImage(at: 14, for: other) == nil, "render revalidates the whole visit")
            }
            check(await net.count() == 3, "scrubbing never fetches the sheet again")
        }
        // The nearest *length*, not the fastest server reply, wins. Only one sprite
        // and one VTT may be requested, regardless of the number of metadata hits.
        for series in [true, false] {
            let meta = series ? m : PlaybackMeta(libraryId: "tt1000021", videoId: "tt1000021",
                type: "movie", name: "Synthetic", poster: nil, season: nil, episode: nil)
            let radius = series ? 150 : 300
            let center = 3580
            func key(_ length: Int) -> String {
                CommunityTrickplay.contentKey(imdbId: meta.libraryId, season: meta.season,
                    episode: meta.episode, duration: Double(length))!
            }
            var item = timed(Double(center) + 0.29)
            item.isEpisode = series
            for offset in [-radius, radius, -10, 10, radius + 10] {
                await net.reset("near")
                var choices = [key(center + offset): 5]
                if abs(offset) == 10 { choices[key(center - 20)] = 0 }
                await net.supply(choices)
                let store = Store()
                store.prime(meta, item); store.run(meta, item); await settle(store)
                let keys = await net.buckets
                let ops = await net.operations
                check(keys.first == key(center) && keys.count == Set(keys).count,
                      "exact step first and no duplicate probes")
                if abs(offset) <= radius {
                    check(store.foundBucket == center + offset && store.move(item, to: 16),
                          "nearest allowed length is usable on the original clock")
                    check(!store.uploadedForCurrentKey && store.communityKey == key(center),
                          "a neighbour cannot satisfy or redirect a local upload")
                    check(ops.count == keys.count + 2 && keys.count <= 1 + 6 * ((abs(offset) + 29) / 30),
                          "bounded batches request only the winning assets")
                } else {
                    let expected = Set(stride(from: center - radius, through: center + radius, by: 10).map(key))
                    check(!store.hasFrames && Set(keys) == expected && ops.count == keys.count,
                          "a miss stops exactly at each title's boundary")
                }
                FixtureClock.now += 1_000
                store.run(meta, item); await settle(store)
                check(await net.count() == ops.count, "both hits and confirmed misses are remembered")
            }
        }
        await net.reset("near")
        await net.supply([CommunityTrickplay.contentKey(imdbId: m.libraryId, season: 1, episode: 1, duration: 100)!: 0])
        let longer = timed(180)
        let tail = Store()
        tail.prime(m, longer); tail.run(m, longer); await settle(tail)
        check(tail.nearby(longer, at: 175) && !tail.shouldSkipCapture(175, longer), "a short sheet's last image is a placeholder only")
        var blockedTail = longer
        blockedTail.window = .init(duration: 180, pending: false, protected: [142..<160])
        check(!tail.nearby(blockedTail, at: 175), "a saved tail cannot bridge a protected scene")
        await net.reset("nearTail")
        await net.supply([CommunityTrickplay.contentKey(imdbId: m.libraryId, season: 1, episode: 1, duration: 3280)!: 0])
        let edge = Store()
        let live = timed(3438.464)
        edge.prime(m, live); edge.run(m, live); await settle(edge)
        check(edge.foundBucket == 3280, "the last shorter episode step is eligible")
        edge.requestPreview(at: 3437, visit: live, current: { live }) {}
        check(edge.visibleImage(at: 3437) != nil && !edge.shouldSkipCapture(3437, live),
              "the extra seconds after the 3430 step use the last tile without claiming a capture")
        var mask = live
        mask.window = .init(duration: 3438.464, pending: false, protected: [3300..<3310])
        check(!edge.nearby(mask, at: 3437), "the last step cannot bridge a protected interval")
        mask.window = .init(duration: 3438.464, pending: false, protected: [], hasHiddenScenes: true)
        check(!edge.nearby(mask, at: 3437), "hidden scenes exclude the last step")
        mask.window = .init(duration: 3438.464, pending: true, protected: [])
        check(!edge.nearby(mask, at: 3437), "pending scene evidence excludes the last step")
        for shift in [-2.49, -0.001, 0.001, 2.49, 5.0, 150.49] {
            await net.reset("held")
            let t = Store(); t.prime(m, v)
            let moved = timed(100 + shift)
            t.target = moved
            _ = t.move(moved, to: 16)
            check(t.scopedFrameKey != nil, "first preview accepts whole-second duration jitter \(shift)")
            check(!t.acceptsCapture(moved), "a display tolerance must never authorize capture \(shift)")
            t.run(m, moved)
            await awaitMetadata()
            t.captureDurations.observe(100 + shift, source: v.owner.source)
            t.configureCommunity(imdbId: m.libraryId, season: m.season, episode: m.episode, duration: 100 + shift)
            t.run(m, moved)
            await net.release()
            await settle(t)
            check(await net.count() == 3 && t.move(moved, to: 16) && t.shouldSkipCapture(16, moved),
                  "duration jitter reuses one saved sheet across in-flight metadata and preview \(shift)")
            check(t.uploadedForCurrentKey == (CommunityTrickplay.durationBucket(100 + shift) == 100), "display reuse cannot populate a different upload bucket")
            t.configureCommunity(imdbId: m.libraryId, season: m.season, episode: m.episode, duration: 100)
            t.run(m, moved)
            check(await net.count() == 3 && t.hasFrames && t.uploadedForCurrentKey, "clock returns to the original bucket without re-fetch")
            let further = timed(250.51)
            check(!t.shouldSkipCapture(16, further), "successive small changes cannot move the anchor \(shift)")
            t.captureDurations.observe(further.window.duration, source: v.owner.source)
            check(!t.shouldSkipCapture(16, moved), "native duration outside the bound cannot suppress a new capture")
        }
        await net.reset("heldMiss")
        let retry = Store(); retry.prime(m, v); retry.run(m, v)
        await awaitMetadata()
        let firstKey = retry.communityKey!
        let shifted = timed(99.999)
        retry.prime(m, shifted)
        let secondKey = retry.communityKey!
        retry.run(m, shifted)
        await net.release()
        await settle(retry)
        retry.run(m, shifted)
        check(!retry.fetching && !retry.hasFrames, "a bucket transition does not reset the retry delay")
        FixtureClock.now += 31
        retry.run(m, shifted)
        await settle(retry)
        check(await net.buckets == [firstKey, secondKey] && firstKey != secondKey && retry.uploadedForCurrentKey,
              "a quiet retry after a miss reads the new measured bucket")
        check(!retry.shouldSkipCapture(16, timed(250.51)), "a successful retry keeps the first clock as its anchor")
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
            if disallow == "duration" { test.captureDurations.observe(250.51, source: a.owner.source) }
            if disallow == "disabled" { Flags.shared.withLock { $0.enabled = false } }
            test.run(meta, a)
            await settle(test)
            let count = await net.count()
            check(count == 0 && !test.hasFrames, "deny before network \(disallow) calls=\(count)")
            Flags.shared.withLock { $0.enabled = true }
        }
        for kind in ["badSprite", "badIndex", "limited", "noIndex", "malformed", "gap"] {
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
        ConnectivityMonitor.shared.networkUse.saving = true
        await net.reset()
        let offlineTrailers = Store()
        offlineTrailers.prime(m, v)
        offlineTrailers.run(m, v)
        await settle(offlineTrailers)
        check(offlineTrailers.move(v, to: 16) && offlineTrailers.shouldSkipCapture(16, v),
              "pausing automatic trailers leaves consented preview reads available")
        ConnectivityMonitor.shared.networkUse.saving = false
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
            case "duration": t.captureDurations.observe(250.51, source: v.owner.source)
            default: break
            }
            await net.release()
            await settle(t)
            let count = await net.count()
            if mode == "saving" {
                check(t.hasFrames && count == 3, "pausing automatic trailers does not cancel a preview lookup")
            } else {
                check(!t.hasFrames && count == 1, "change after metadata should skip assets \(mode) calls=\(count)")
            }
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
