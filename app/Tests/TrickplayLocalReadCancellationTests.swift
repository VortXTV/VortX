import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import AppKit

/// The real hosted reader stops between transfer stages while the user keeps dragging.
actor HostedDragFixture {
    static let shared = HostedDragFixture()
    private var assets = [String: Data]()
    private var paused = [String: [CheckedContinuation<Void, Never>]]()
    private(set) var calls = [String]()

    func reset(manifest: Data, sprite: Data) {
        precondition(paused.isEmpty)
        assets = ["vtt": manifest, "jpg": sprite]
        calls = []
    }

    func read(_ url: URL) async -> Data? {
        let stage = url.pathExtension
        calls.append(stage)
        await withCheckedContinuation { paused[stage, default: []].append($0) }
        return assets[stage]
    }

    func waitFor(_ stage: String) async {
        for _ in 0..<500 {
            if paused[stage] != nil { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
        fatalError("missing transfer stage \(stage) after \(calls)")
    }

    func release(_ stage: String) {
        for waiter in paused.removeValue(forKey: stage) ?? [] { waiter.resume() }
    }
}

@main @MainActor
private enum TrickplayLocalReadCancellationTests {
    static var checks = 0
    static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        checks += 1
        guard condition() else { fatalError(message) }
    }

    static func frame(_ red: UInt8) -> (NSImage, Data) {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32)!
        let color = NSColor(deviceRed: Double(red) / 255, green: 0, blue: 0, alpha: 1)
        for y in 0..<2 { for x in 0..<2 { bitmap.setColor(color, atX: x, y: y) } }
        let data = bitmap.representation(using: .png, properties: [:])!
        return (NSImage(data: data)!, data)
    }

    static func value(_ image: NSImage?) -> Int? {
        guard let data = image?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data),
              let color = bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB) else { return nil }
        // Compare deliberately dark/light fixtures across AppKit color-profile conversion.
        return color.redComponent > 0.5 ? 210 : 40
    }

    static func read(_ cache: LocalTrickplayFrameCache, key: String, time: Double) async -> Int? {
        await withCheckedContinuation { continuation in
            cache.imageAsync(for: key, time: time, lease: TrickplayLocalReadLease()) {
                continuation.resume(returning: value($0))
            }
        }
    }

    static func settles(_ preview: PreviewHarness, to expected: Int, line: Int = #line) async {
        for _ in 0..<100 {
            if value(preview.image) == expected { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        fatalError("preview did not replace its placeholder with saved frame \(expected) at line \(line)")
    }

    static func testDurationReuse(cache: LocalTrickplayFrameCache, disk: TrickplayFrameDiskStore,
                                  data: Data) async throws {
        func keys(_ seconds: Double, viewer: String = "viewer", media: String = "episode",
                  file: String? = "release") -> SeekPreviewFrameKeys {
            SeekPreviewFrameKeys(viewer: viewer, media: media, file: file, duration: seconds)!
        }
        let original = keys(3689.518)
        expect(original.primary == keys(3689.519).primary && original.primary == keys(3689.5).primary,
               "different players must agree on nearest whole second with halves rounded up")
        expect(original.primary != keys(3689.499).primary, "half second boundary")
        let adjacent = keys(3692.49)
        expect(adjacent.alternatives.contains(original.primary) && keys(3687.5).alternatives.contains(original.primary),
               "two seconds inclusive across a duration boundary")
        for other in [keys(3687.499), keys(3692.5), keys(3690, viewer: "other"),
                      keys(3690, media: "other"), keys(3690, file: "other"), keys(3690, file: nil)] {
            expect(other.primary != original.primary && !other.alternatives.contains(original.primary),
                   "an incompatible file, profile, episode or duration must not borrow previews")
        }
        expect(keys(3690, file: nil).primary != keys(3690, file: nil).primary,
               "unproven files remain limited to a single visit")
        for invalid in [Double.nan, .infinity, -.infinity, -1, 0, 604_801] {
            expect(SeekPreviewFrameKeys(viewer: "v", media: "e", file: "f", duration: invalid) == nil,
                   "invalid duration must not become a key")
        }

        func preview(_ keys: SeekPreviewFrameKeys, time: Double) -> PreviewHarness {
            let host = PreviewHarness(cache: cache, key: keys.primary)
            host.readAliases(keys.alternatives)
            let timeline = SeekPreviewWindow(duration: 3692, pending: false, protected: [])
            host.schedulePreview(time: time, in: timeline, delay: 0, current: { true }) { host.show(time: time) }
            return host
        }
        try disk.write(data, mediaKey: original.primary, bucket: 15)
        let switched = preview(adjacent, time: 30)
        await settles(switched, to: 40)
        expect(cache.exactMemoryImage(for: adjacent.primary, time: 30) == nil,
               "a cross-player hit must never move the original duration anchor")
        switched.clear()
        let outside = preview(keys(3692.5), time: 30)
        _ = await read(cache, key: "barrier", time: 30)
        expect(outside.image == nil, "the small warm set cannot admit a wider lookup without a verified visit")
        outside.clear()

        let name = ["viewer", "episode", "release", String(3689.518.bitPattern)]
            .map { String($0.utf8.count) + ":" + $0 }.joined()
        let legacy = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
        try disk.write(data, mediaKey: legacy, bucket: 100)
        let reopened = preview(original, time: 200)
        await settles(reopened, to: 40)
        expect(value(reopened.visibleImage(at: 200)) == 40, "restore the previous build's exact cache")
        reopened.clear()
    }

    static func testHostedDrag(cache: LocalTrickplayFrameCache, disk: TrickplayFrameDiskStore) async throws {
        let edition = HostedScrubPreview.Edition(torrent: false, videoHash: "0123456789abcdef", videoSize: 123)!
        let preview = HostedScrubPreview(origin: URL(string: "https://preview.invalid")!, type: "series",
            id: "tt1234567", video: "tt1234567:1:2", season: 1, episode: 2, duration: 60, edition: edition)!
        let canvas = CGContext(data: nil, width: 320, height: 90, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        canvas.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
        canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 160, y: 0, width: 160, height: 90))
        let bytes = NSMutableData()
        let encoder = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(encoder, canvas.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(encoder))
        let sprite = bytes as Data
        let checksum = SHA256.hash(data: sprite).map { String(format: "%02x", $0) }.joined()
        let index = Data("""
        WEBVTT

        NOTE VORTX-EDITION-V1 \(edition.localFingerprint) \(checksum)

        00:00:00.000 --> 00:00:30.000
        2.jpg#xywh=0,0,160,90

        00:00:30.000 --> 00:01:00.000
        2.jpg#xywh=160,0,160,90
        """.utf8)
        let reader = HostedDragFixture.shared
        await reader.reset(manifest: index, sprite: sprite)
        let host = PreviewHarness(cache: cache, key: "hosted")
        var visit = SeekPreviewVisit(window: .init(duration: 60, pending: false, protected: []), edition: edition)
        let claim = HostedScrubClaim(source: visit.owner.source, preview: preview, localKey: "hosted",
                                     grantID: HostedPreviewConsent.shared.grant!)
        host.observeNativeCaptureDuration(60, source: claim.source)
        func move(_ t: Double) {
            host.requestPreview(at: t, visit: visit, current: { visit }) {
                host.showPreview(time: t) { claim }
            }
        }
        move(8)
        await reader.waitFor("vtt")
        visit.window = .init(duration: 62.49, pending: false, protected: [])
        host.observeNativeCaptureDuration(62.49, source: claim.source)
        expect(host.hostedDuration(62.49, for: claim.source) == 60, "two seconds from the original remain valid")
        for t in [15.0, 17, 22, 28] { move(t); await Task.yield() }
        expect(host.hostedAttempts == 1 && host.fetching, "drag exhausted the hosted preview request budget")
        await reader.release("vtt")
        await reader.waitFor("jpg")
        visit.window = .init(duration: 57.5, pending: false, protected: [])
        host.observeNativeCaptureDuration(57.5, source: claim.source)
        for t in [29.0, 25, 31, 42] { move(t); await Task.yield() }
        await reader.release("jpg")
        await settles(host, to: 210)
        let calls = await reader.calls
        expect(calls == ["vtt", "jpg"], "one manifest and one image per allowed drag")
        expect(host.visibleImage(at: 8) == nil && value(host.visibleImage(at: 42)) == 210,
               "late sheet renders the last tile only")
        move(3)
        expect(value(host.visibleImage(at: 3)) == 40, "completed hosted sheet remains reusable")
        visit.window = .init(duration: 165, pending: false, protected: [])
        host.observeNativeCaptureDuration(165, source: claim.source)
        move(155)
        expect(value(host.visibleImage(at: 155)) == 210, "hosted tail reuses the last picture without stretching")
        let (own, localData) = frame(40)
        cache.store(image: own, data: localData, for: host.currentKey!, time: 100)
        _ = await read(cache, key: "barrier", time: 10)
        move(100)
        expect(host.visibleImage(at: 100) === own, "Instant must prefer the local picture to a warm sheet")
        try disk.write(localData, mediaKey: host.currentKey!, bucket: 75)
        move(150)
        expect(value(host.visibleImage(at: 150)) == 210, "warm hosted picture fills the disk wait")
        await settles(host, to: 40)
        expect(value(host.visibleImage(at: 150)) == 40, "local disk wins even after the hosted sheet loaded")
        let after = await reader.calls
        expect(after == calls, "moving on a warm sheet does not redownload it")
        move(3)
        host.observeNativeCaptureDuration(210.49, source: claim.source)
        expect(host.hostedDuration(210.49, for: claim.source) == 60 && host.visibleImage(at: 3) != nil,
               "a valid episode window retains the same sheet")
        host.observeNativeCaptureDuration(210.51, source: claim.source)
        expect(host.hostedDuration(210.51, for: claim.source) == nil && host.visibleImage(at: 3) == nil,
               "successive changes cannot walk the original episode anchor")
        host.clear()

        for mode in ["hide", "source", "scene", "grant", "stale", "duration", "settling"] {
            await reader.reset(manifest: index, sprite: sprite)
            HostedPreviewConsent.shared.grant = UUID()
            let player = PreviewHarness(cache: cache, key: "hosted")
            var target = SeekPreviewVisit(window: .init(duration: 60, pending: false, protected: []), edition: edition)
            let original = target.owner.source
            player.observeNativeCaptureDuration(60, source: original)
            let initial = HostedScrubClaim(source: original, preview: preview, localKey: "hosted",
                grantID: HostedPreviewConsent.shared.grant!)
            var visible = true
            func request(_ time: Double) {
                player.requestPreview(at: time, visit: target, current: { visible ? target : nil }) {
                    player.showPreview(time: time) { initial }
                }
            }
            request(8)
            await reader.waitFor("vtt")
            await reader.release("vtt")
            await reader.waitFor("jpg")
            switch mode {
            case "hide": player.clear()
            case "source":
                target.owner.source = .init()
                player.observeNativeCaptureDuration(60, source: target.owner.source)
            case "scene":
                target.window = .init(duration: 60, pending: false, protected: [18..<24], hasHiddenScenes: true)
                // A new position outside the protected scene must still invalidate the old read.
                player.options.delay = .long
                target.options = player.options
                request(42)
            case "grant": HostedPreviewConsent.shared.grant = nil
            case "stale": visible = false
            case "duration":
                player.observeNativeCaptureDuration(62, source: original)
                player.observeNativeCaptureDuration(210.5, source: original)
            default:
                player.options.delay = .long
                target.options = player.options
                request(42)
            }
            if mode != "stale" && mode != "settling" {
                expect(!player.fetching, "pending hosted read must retire on \(mode)")
            }
            await reader.release("jpg")
            if mode == "settling" {
                await settles(player, to: 210)
                expect(value(player.visibleImage(at: 42)) == 210 && player.hostedAttempts == 1,
                       "a completed sheet can satisfy the latest target during the debounce")
            } else {
                for _ in 0..<200 where player.fetching { try? await Task.sleep(for: .milliseconds(2)) }
                expect(!player.fetching && player.image == nil, "delayed image escaped after \(mode)")
            }
            player.clear()
        }
    }

    static func testWideReplay(cache: LocalTrickplayFrameCache, disk: TrickplayFrameDiskStore) async throws {
        let edition = HostedScrubPreview.Edition(torrent: false, videoHash: "0123456789abcdef", videoSize: 123)!
        let other = HostedScrubPreview.Edition(torrent: false, videoHash: "0123456789abcdef", videoSize: 124)!
        func mounted(_ duration: Double, title: String, episode: Bool, engine: Int,
                     viewer: String = "a", file: HostedScrubPreview.Edition?, blocked: Bool = false) -> PreviewHarness {
            let player = PreviewHarness(cache: cache, key: title)
            player.viewer.viewer.stamp = viewer
            var state = SeekPreviewVisit(window: .init(duration: duration, pending: false,
                protected: blocked ? [32..<34] : [], hasHiddenScenes: blocked), edition: file)
            state.owner.source.engine = engine
            state.owner.viewer = player.viewer
            state.isEpisode = episode
            let visit = state
            let cursor = blocked ? 37.0 : 30.0
            player.observeNativeCaptureDuration(duration, source: visit.owner.source)
            player.requestPreview(at: cursor, visit: visit, current: { visit }) { player.show(time: cursor) }
            return player
        }
        for series in [true, false] {
            let media = series ? "v:tt1234567:tt1234567:1:3" : "v:tt1234567:tt1234567"
            let limit = series ? 150.0 : 300.0
            let initial = mounted(3438, title: media, episode: series, engine: 1, file: edition)
            let primary = initial.currentKey!
            let originalName = ["a", media, edition.localFingerprint, "s3438"]
                .map { String($0.utf8.count) + ":" + $0 }.joined()
            let stored = SHA256.hash(data: Data(originalName.utf8)).map { String(format: "%02x", $0) }.joined()
            expect(primary == stored, "keep the exact on-disk format")
            initial.clear()
            try disk.write(frame(40).1, mediaKey: primary, bucket: 15)
            for offset in [-limit, -3.0, 3.0, limit] {
                let player = mounted(3438 + offset, title: media, episode: series, engine: 2, file: edition)
                await settles(player, to: 40)
                expect(value(player.visibleImage(at: 30)) == 40, "a different engine finds the verified frame")
                expect(player.currentKey != primary && disk.data(mediaKey: player.currentKey!, bucket: 15) == nil &&
                       cache.exactMemoryImage(for: player.currentKey!, time: 30) == nil, "read-only duration alias")
                player.clear()
            }
            for rejected in [
                mounted(3438 - limit - 1, title: media, episode: series, engine: 2, file: edition),
                mounted(3438 + limit + 1, title: media, episode: series, engine: 2, file: edition),
                mounted(3441, title: media, episode: series, engine: 2, viewer: "b", file: edition),
                mounted(3441, title: media + ":other", episode: series, engine: 2, file: edition),
                mounted(3441, title: media, episode: series, engine: 2, file: other),
                mounted(3441, title: media, episode: series, engine: 2, file: nil),
                mounted(3441, title: media, episode: series, engine: 2, file: edition, blocked: true)
            ] {
                _ = await read(cache, key: "barrier", time: 10)
                expect(rejected.image == nil, "wide lookup must retain viewer, media, cut, radius and scene guards")
                rejected.clear()
            }
        }
    }

    static func testAccountRestart(directory: URL) async throws {
        let slot = "test-account"
        let disk = TrickplayFrameDiskStore(directory: directory)
        for series in [true, false] {
            let media = series ? "v:show:show:1:4" : "v:film:film"
            let title = SeekPreviewFrameKeys(viewer: slot, media: media, file: "title", duration: 3600)!
            let key = "renderer:" + title.primary
            let cache = LocalTrickplayFrameCache(diskWorker: .init(directory: directory))
            let host = PreviewHarness(cache: cache, key: media)
            let controller = AetherEngineController()
            var state = SeekPreviewVisit(window: .init(duration: 3600, pending: false, protected: []),
                                         accountMedia: media, isEpisode: series)
            state.owner.viewer.accountPreviewNamespace = slot
            let visit = state // No stable file fingerprint on the first watch.
            host.viewer = visit.owner.viewer
            host.observeNativeCaptureDuration(3600, source: visit.owner.source)
            expect(host.captureAether(at: 1200, player: controller, now: ProcessInfo.processInfo.systemUptime,
                firstFrame: 0, displaySettled: true, current: { visit }), "identified title can sample on the first watch")
            controller.request?(frame(210).0)
            for _ in 0..<200 where cache.exactMemoryImage(for: key, time: 1200) == nil {
                try? await Task.sleep(for: .milliseconds(3))
            }
            _ = await read(cache, key: "barrier", time: 10)
            let receipt = disk.captureReceiptName(mediaKey: key, bucket: 600)
            expect(disk.data(mediaKey: key, bucket: 600) != nil && host.sessionFrames.isEmpty &&
                   !FileManager.default.fileExists(atPath: directory.appendingPathComponent(receipt).path),
                   "the extra account picture must never create upload evidence")
            host.clear()

            func reopen(_ seconds: Double, namespace: String? = "test-account", title: String? = nil,
                        eligible: Bool = true, hidden: Bool = false, pending: Bool = false,
                        exact: Bool = false, covered: Bool = false, expected: Int? = nil) async {
                let id = title ?? media
                let cold = LocalTrickplayFrameCache(diskWorker: .init(directory: directory))
                let target = PreviewHarness(cache: cold, key: id)
                if covered { target.coveringTile = frame(40).0 }
                let link = exact ? "my-file" : "refreshed-link"
                var item = SeekPreviewVisit(window: .init(duration: seconds, pending: pending, protected: [], hasHiddenScenes: hidden),
                    localFile: link, accountMedia: eligible ? id : nil, isEpisode: series)
                item.owner.source.engine = 2
                item.owner.viewer.viewer.stamp = "another-profile"
                item.owner.viewer.accountPreviewNamespace = namespace
                let fresh = item
                if exact {
                    let own = SeekPreviewFrameKeys(viewer: "another-profile", media: id, file: link, duration: seconds)!
                    let (image, data) = frame(40)
                    cold.store(image: image, data: data, for: own.primary, time: 1200)
                }
                target.viewer = fresh.owner.viewer
                target.observeNativeCaptureDuration(seconds, source: fresh.owner.source)
                target.requestPreview(at: 1200, visit: fresh, current: { fresh }) { target.show(time: 1200) }
                for _ in 0..<200 where target.pendingLocalReadToken != nil {
                    try? await Task.sleep(for: .milliseconds(3))
                }
                expect(target.pendingLocalReadToken == nil && value(target.visibleImage(at: 1200, for: fresh)) == expected,
                       "restart at \(seconds) for \(id) expected \(String(describing: expected)), got \(String(describing: value(target.image)))")
                if covered {
                    expect((target.image === target.coveringTile) == !exact,
                           "an exact resident frame wins, but a different playback link must yield to the covering tile")
                }
                target.clear()
            }
            let limit = series ? 150.0 : 300.0
            await reopen(3600 - limit, expected: 210)
            await reopen(3600 + limit, expected: 210)
            await reopen(3602, expected: 210)
            await reopen(3600, covered: true, expected: 40)
            await reopen(3600, exact: true, covered: true, expected: 40)
            await reopen(3601 + limit)
            await reopen(3600, namespace: "other-account")
            await reopen(3600, namespace: nil)
            await reopen(3600, title: media + "-different")
            await reopen(3600, eligible: false)
            await reopen(3600, hidden: true)
            await reopen(3600, pending: true)
            AetherEngineController.allowsScrubPreviews = false
            await reopen(3600)
            AetherEngineController.allowsScrubPreviews = true
            await reopen(3600, exact: true, expected: 40)
            // A cold read must not extend a picture's lifetime in the memory cache.
            final class Clock { var instant = Date() }
            let clock = Clock()
            let last = LocalTrickplayFrameCache(diskWorker: .init(directory: directory), now: { clock.instant })
            let path = directory.appendingPathComponent(disk.captureFrameName(mediaKey: key, bucket: 600)).path
            try FileManager.default.setAttributes([.modificationDate: clock.instant.addingTimeInterval(-47 * 3600)], ofItemAtPath: path)
            let old = await read(last, key: key, time: 1200)
            expect(old == 210, "a picture saved 47 hours ago is still valid")
            clock.instant.addTimeInterval(2 * 3600)
            expect(last.exactMemoryImage(for: key, time: 1200) == nil &&
                   last.placeholder(for: [key], time: 1200, allowed: 596..<605) == nil,
                   "the original age must survive a disk read and apply to warm placeholders")
            // The first scrub after a long break can precede the first new capture.
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-49 * 3600)], ofItemAtPath: path)
            await reopen(3600)
        }
    }

    static func testCorrectedAccountDuration(directory: URL) async {
        let cache = LocalTrickplayFrameCache(diskWorker: .init(directory: directory))
        let media = "v:series:series:3:4"
        let player = AetherEngineController()
        let host = PreviewHarness(cache: cache, key: media)
        var state = SeekPreviewVisit(window: .init(duration: 3600, pending: false, protected: []), accountMedia: media)
        state.owner.viewer.accountPreviewNamespace = "playback-account"
        let initial = state
        host.viewer = initial.owner.viewer
        host.observeNativeCaptureDuration(3600, source: initial.owner.source)
        host.requestPreview(at: 10, visit: initial, current: { initial }) { host.show(time: 10) }
        host.clear()
        state.window = .init(duration: 3700, pending: false, protected: [])
        let corrected = state
        host.observeNativeCaptureDuration(3700, source: corrected.owner.source)
        expect(host.captureAether(at: 300, player: player, now: ProcessInfo.processInfo.systemUptime,
            firstFrame: 0, displaySettled: true, current: { corrected }), "corrected timeline permits capture")
        player.request?(frame(203).0)
        let k = "renderer:" + host.currentKey!
        for _ in 0..<200 where cache.exactMemoryImage(for: k, time: 300) == nil {
            try? await Task.sleep(for: .milliseconds(3))
        }
        _ = await read(cache, key: "barrier", time: 10)
        let disk = TrickplayFrameDiskStore(directory: directory)
        func stored(_ seconds: Double) -> Bool {
            let key = SeekPreviewFrameKeys(viewer: "playback-account", media: media, file: "title", duration: seconds)!
            return disk.data(mediaKey: "renderer:" + key.primary, bucket: 150) != nil
        }
        expect(stored(3700) && !stored(3600), "a corrected episode must not match a 3500-second watch using the initial duration")
        host.clear()
    }

    static func testPlaybackStills(directory: URL) async {
        let cache = LocalTrickplayFrameCache(diskWorker: .init(directory: directory))
        let disk = TrickplayFrameDiskStore(directory: directory)
        let player = AetherEngineController()
        let visit = SeekPreviewVisit(window: .init(duration: 3600, pending: false, protected: []),
            edition: .init(torrent: false, videoHash: "1234567890ABCDEF", videoSize: 499))
        let host = PreviewHarness(cache: cache, key: "dv-episode")
        host.observeNativeCaptureDuration(3600, source: visit.owner.source)
        let clock = ProcessInfo.processInfo.systemUptime
        func tick(_ offset: Double, settled: Bool = true) -> Bool {
            host.captureAether(at: 1200 + offset, player: player, now: clock + offset, firstFrame: clock - 30,
                               displaySettled: settled, current: { visit })
        }
        expect(!tick(-1) && !tick(0, settled: false), "UHD waits for playback and display settling")
        expect(tick(0) && !tick(10) && !tick(29), "UHD samples no more than once every 30 seconds")
        let key = "renderer:" + host.currentKey!
        player.request?(frame(205).0)
        for _ in 0..<200 where cache.exactMemoryImage(for: key, time: 1200) == nil {
            try? await Task.sleep(for: .milliseconds(2))
        }
        _ = await read(cache, key: "barrier", time: 10)
        let receipt = disk.captureReceiptName(mediaKey: key, bucket: 600)
        expect(disk.data(mediaKey: key, bucket: 600) != nil && host.image == nil &&
               disk.data(mediaKey: host.currentKey!, bucket: 600) == nil && host.sessionFrames.isEmpty &&
               !FileManager.default.fileExists(atPath: directory.appendingPathComponent(receipt).path),
               "background pictures are renderer only, never shown or contributed at capture time")
        expect(tick(30), "the next playhead sample is eligible")
        let previous = player.request
        host.requestPreview(at: 600, visit: visit, current: { visit }) {
            host.show(time: 600)
            host.showAetherFallback(at: 600, player: player, current: { true })
        }
        previous?(frame(42).0)
        player.request?(frame(190).0)
        expect(value(host.visibleImage(at: 600)) == 210 && !tick(60), "a scrub wins over an in-flight and a subsequent sample")
        host.clear()
        _ = await read(cache, key: "barrier", time: 10)
        expect(disk.data(mediaKey: key, bucket: 615) == nil, "a superseded capture cannot write a file")
        let restored = LocalTrickplayFrameCache(diskWorker: .init(directory: directory))
        let next = PreviewHarness(cache: restored, key: "dv-episode")
        var resumed = visit
        resumed.owner.session = "resume-at-minute-40"
        resumed.owner.source = .init(engine: 2)
        next.observeNativeCaptureDuration(3600, source: resumed.owner.source)
        next.requestPreview(at: 1200, visit: resumed, current: { resumed }) { next.show(time: 1200) }
        await settles(next, to: 210)
        expect(value(next.visibleImage(at: 1200)) == 210, "a new session can seek to minute 20 from disk")
        next.clear()
        AetherEngineController.allowsScrubPreviews = false
        expect(!tick(61), "disabled Aether previews never start background work")
        AetherEngineController.allowsScrubPreviews = true
        host.enabled = false
        expect(!tick(62), "disabled seek previews never start a capture")
        host.enabled = true
        var hidden = visit
        hidden.window.hasHiddenScenes = true
        expect(!host.captureAether(at: 1510, player: player, now: clock + 310, firstFrame: clock,
            displaySettled: true, current: { hidden }), "no approximate captures on a hidden-scene timeline")
        expect(player.periodic == [1200, 1230], "only eligible positions reached the background decoder")
        player.needsConservativePreviewCadence = false
        expect(tick(315) && !tick(320) && tick(325), "lower resolutions keep the viewer cadence")
    }

    static func testAetherReuse(directory: URL) async {
        let disk = TrickplayFrameDiskStore(directory: directory)
        let cache = LocalTrickplayFrameCache(diskWorker: .init(directory: directory))
        let host = PreviewHarness(cache: cache, key: "renderer-replay")
        let source = AetherEngineController()
        let edition = HostedScrubPreview.Edition(torrent: false, videoHash: "1234567890ABCDEF", videoSize: 42)!
        let visit = SeekPreviewVisit(window: .init(duration: 300, pending: false, protected: []), edition: edition)
        host.observeNativeCaptureDuration(300, source: visit.owner.source)
        host.requestPreview(at: 17, visit: visit, current: { visit }) {
            host.show(time: 17)
            host.showAetherFallback(at: 17, player: source, current: { true })
        }
        let key = "renderer:" + host.currentKey!
        _ = await read(cache, key: "barrier", time: 10)
        source.request?(frame(188).0)
        expect(value(host.visibleImage(at: 17)) == 210, "actual scrub returns immediately")
        let rendererImage = host.visibleImage(at: 17)
        host.receiveCoveringTile(frame(114).0)
        expect(host.visibleImage(at: 17) === rendererImage,
               "a late sheet must not discard the current renderer still or invalidate its pending JPEG")
        for _ in 0..<200 {
            if cache.exactMemoryImage(for: key, time: 17) != nil { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        _ = await read(cache, key: "barrier", time: 10)
        expect(disk.data(mediaKey: key, bucket: 8) != nil,
               "Aether's verified cache-backed image was discarded after presentation")
        let receipt = disk.captureReceiptName(mediaKey: key, bucket: 8)
        expect(host.sessionFrames.isEmpty && disk.data(mediaKey: host.currentKey!, bucket: 8) == nil
               && !FileManager.default.fileExists(atPath: directory.appendingPathComponent(receipt).path),
               "on-demand stills have no contribution frame or durable upload receipt")
        host.clear()

        let restored = LocalTrickplayFrameCache(diskWorker: .init(directory: directory))
        let other = PreviewHarness(cache: restored, key: "renderer-replay")
        var remount = visit
        remount.owner.source = .init(engine: 2)
        remount.window = .init(duration: 450, pending: false, protected: [])
        other.observeNativeCaptureDuration(450, source: remount.owner.source)
        other.requestPreview(at: 17, visit: remount, current: { remount }) { other.show(time: 17) }
        await settles(other, to: 210)
        expect(value(other.visibleImage(at: 17)) == 210, "a different player can restore the approved still from disk")
        other.clear()

        for mode in ["hide a different scene", "turn off Aether previews"] {
            AetherEngineController.allowsScrubPreviews = mode != "turn off Aether previews"
            let guarded = PreviewHarness(cache: restored, key: "renderer-replay")
            var protected = remount
            if mode == "hide a different scene" {
                protected.window = .init(duration: 450, pending: false, protected: [99..<105], hasHiddenScenes: true)
            }
            guarded.observeNativeCaptureDuration(450, source: protected.owner.source)
            guarded.requestPreview(at: 17, visit: protected, current: { protected }) { guarded.show(time: 17) }
            _ = await read(restored, key: "barrier", time: 10)
            expect(guarded.image == nil, "do not treat approximate renderer still as a precise capture after " + mode)
            guarded.clear()
        }
        AetherEngineController.allowsScrubPreviews = true

        for mode in ["unknown", "binding", "changed", "black", "hidden"] {
            let candidate = PreviewHarness(cache: cache, key: "renderer-" + mode)
            var v = visit
            if mode == "unknown" { v.edition = nil }
            if mode == "hidden" {
                v.window = .init(duration: 300, pending: false, protected: [40..<51], hasHiddenScenes: true)
            }
            candidate.observeNativeCaptureDuration(300, source: v.owner.source)
            source.request = nil
            var owns = true
            candidate.requestPreview(at: 17, visit: v, current: { v }) {
                candidate.show(time: 17)
                candidate.showAetherFallback(at: 17, player: source, current: { owns })
            }
            let candidateKey = "renderer:" + candidate.currentKey!
            _ = await read(cache, key: "barrier", time: 10)
            if mode == "binding" { owns = false }
            source.request?(frame(mode == "black" ? 0 : 210).0)
            if mode == "changed" { candidate.clear() }
            try? await Task.sleep(for: .milliseconds(35))
            _ = await read(cache, key: "barrier", time: 10)
            expect(disk.data(mediaKey: candidateKey, bucket: 8) == nil,
                   "do not persist unauthorized, stale or black renderer image: \(mode)")
            candidate.clear()
        }
    }

    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("frames")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let worker = LocalTrickplayDiskWorker(directory: directory)
        let cache = LocalTrickplayFrameCache(diskWorker: worker)
        let disk = TrickplayFrameDiskStore(directory: directory)
        let (recent, recentData) = frame(210)
        let (old, oldData) = frame(40)
        let fallback = PreviewHarness(cache: cache, key: "no-cache")
        fallback.localCacheKey = nil
        let controller = AetherEngineController()
        let openTimeline = SeekPreviewWindow(duration: 100, pending: false, protected: [])
        fallback.schedulePreview(time: 12, in: openTimeline, delay: 0, current: { true }) {
            fallback.show(time: 12)
        }
        fallback.showAetherFallback(at: 12, player: controller, current: { true })
        controller.request?(recent)
        expect(fallback.image === recent && fallback.previewState == .ready,
               "the active renderer can fill a missing local preview")
        // The old shared key cannot identify a cut. Seed a plausible tile under it and
        // require an unrelated physical load to remain empty until its own image arrives.
        cache.store(image: old, data: oldData, for: "title-600", time: 14)
        fallback.localCacheKey = "viewer-episode-cut-b-600"
        let restricted = SeekPreviewWindow(duration: 100, pending: false, protected: [13..<17], hasHiddenScenes: true)
        controller.request = nil
        fallback.schedulePreview(time: 14, in: restricted, delay: 0, current: { true }) {
            fallback.show(time: 14)
        }
        fallback.showAetherFallback(at: 14, player: controller, current: { true })
        expect(controller.request == nil, "an explicit hidden scene cannot request a renderer image")
        _ = await read(cache, key: "viewer-episode-cut-b-600", time: 14)
        expect(fallback.image == nil, "a same-time tile from another cut must not be used")
        fallback.localCacheKey = nil
        fallback.clear()
        fallback.schedulePreview(time: 16, in: openTimeline, delay: 0, current: { true }) {
            fallback.show(time: 16)
        }
        fallback.showAetherFallback(at: 16, player: controller, current: { true })
        fallback.show(time: 17)
        controller.request?(recent)
        expect(fallback.image == nil, "delayed player callback must not paint a different time")
        fallback.showAetherFallback(at: 17, player: controller, current: { true })
        fallback.clear()
        controller.request?(recent)
        expect(fallback.image == nil && fallback.previewState == .hidden, "clear retires the pending extraction")
        for invalid in [-1.0, .infinity, .nan, 1e16, .greatestFiniteMagnitude] {
            cache.store(image: recent, data: recentData, for: "invalid", time: invalid)
            let result = await read(cache, key: "invalid", time: invalid)
            expect(result == nil, "invalid scrub must complete without reading a different frame")
            expect(cache.exactMemoryImage(for: "invalid", time: 0) == nil,
                "invalid capture must not overwrite the first frame")
        }
        // The downloaded watch left only disk frames; this session has two recent resident captures.
        try disk.write(oldData, mediaKey: "episode-a", bucket: 10)
        cache.store(image: recent, data: recentData, for: "episode-a", time: 600)
        cache.store(image: recent, data: recentData, for: "episode-a", time: 610)
        _ = await read(cache, key: "episode-a", time: 610) // drain both stores
        let preview = PreviewHarness(cache: cache, key: "episode-a")
        preview.show(time: 20)
        expect(value(preview.image) == 210, "warm fallback must remain immediate while disk is read")
        await settles(preview, to: 40)
        expect(value(preview.image) == 40, "exact prior-watch disk frame must replace future memory placeholder")

        // A nearby capture can be from a completely different scene than the tile at the thumb.
        for source in ["warm", "cold", "exact"] {
            let key = "covered-" + source
            let view = PreviewHarness(cache: cache, key: key)
            view.coveringTile = frame(114).0
            if source == "warm" {
                cache.store(image: recent, data: recentData, for: key, time: 46)
            } else {
                try disk.write(oldData, mediaKey: key, bucket: source == "exact" ? 10 : 20)
            }
            view.schedulePreview(time: 20, in: openTimeline, delay: 0, current: { true }) {
                view.show(time: 20)
            }
            expect(view.image === view.coveringTile, "show the covering tile before an approximate resident frame")
            for _ in 0..<200 where view.pendingLocalReadToken != nil {
                try? await Task.sleep(for: .milliseconds(3))
            }
            let settled = view.visibleImage(at: 20)
            expect(view.pendingLocalReadToken == nil && (source == "exact" ? value(settled) == 40 && settled !== view.coveringTile
                                                                        : settled === view.coveringTile),
                   "only this file’s matching bucket may replace the covering tile")
            view.clear()
        }

        let window = SeekPreviewWindow(duration: 900, pending: false, protected: [21..<40])
        let bounded = PreviewHarness(cache: cache, key: "episode-a")
        var fired = 0
        bounded.schedulePreview(time: 20, in: window, delay: 0, current: { true }) {
            fired += 1
            bounded.show(time: 20)
        }
        _ = await read(cache, key: "episode-a", time: 20)
        expect(fired == 1 && bounded.image == nil, "a two-second bucket crossing the protected edge and distant placeholders are hidden")
        bounded.schedulePreview(time: 25, in: window, delay: 0, current: { true }) { fired += 1 }
        expect(fired == 1 && bounded.image == nil && bounded.previewState == .hidden,
               "no capture, fetch or placeholder inside a protected scene")
        bounded.schedulePreview(time: 600, in: window, delay: 1, current: { false }) { fired += 1 }
        bounded.schedulePreview(time: 610, in: window, delay: 5, current: { true }) { fired += 1 }
        bounded.clear()
        try? await Task.sleep(for: .milliseconds(20))
        expect(fired == 1 && bounded.image == nil, "a stale viewer and a cancelled delay cannot request any picture")
        bounded.schedulePreview(time: 610, in: window, delay: 0, current: { true }) { bounded.show(time: 610) }
        expect(value(bounded.image) == 210, "the exact current frame survives a protected scene elsewhere")
        bounded.clear()

        try disk.write(oldData, mediaKey: "episode-b", bucket: 300)
        cache.store(image: recent, data: recentData, for: "episode-b", time: 590)
        _ = await read(cache, key: "episode-b", time: 590)
        preview.clear(); preview.localCacheKey = "episode-b"
        preview.show(time: 600)
        expect(value(preview.image) == 210, "earlier memory remains an immediate placeholder")
        await settles(preview, to: 40)
        expect(value(preview.image) == 40, "exact disk frame beats memory inside primary lookback")

        try disk.write(oldData, mediaKey: "nearest", bucket: 505)
        cache.store(image: recent, data: recentData, for: "nearest", time: 1100)
        _ = await read(cache, key: "nearest", time: 1100)
        let nearer = await read(cache, key: "nearest", time: 1000)
        expect(nearer == 40,
               "nearer future disk frame beats farther resident frame")
        try disk.write(oldData, mediaKey: "tie", bucket: 510)
        cache.store(image: recent, data: recentData, for: "tie", time: 980)
        _ = await read(cache, key: "tie", time: 980)
        let primary = await read(cache, key: "tie", time: 1000)
        expect(primary == 210,
               "at-or-before coverage retains priority over a future frame")
        try disk.write(oldData, mediaKey: "future-tie", bucket: 510)
        cache.store(image: recent, data: recentData, for: "future-tie", time: 220)
        _ = await read(cache, key: "future-tie", time: 220)
        let tied = await read(cache, key: "future-tie", time: 620)
        expect(tied == 40,
               "equal-distance nearest disk/resident tie chooses higher future bucket")
        let isolated = await read(cache, key: "another-episode", time: 20)
        expect(isolated == nil,
               "same time in a different episode cannot reuse another episode's images")

        // An older out-of-window capture must not hide an admitted later capture on disk.
        let crossing = PreviewHarness(cache: cache, key: "crossing")
        try disk.write(oldData, mediaKey: "crossing", bucket: 14)
        try disk.write(recentData, mediaKey: "crossing", bucket: 45)
        crossing.schedulePreview(time: 80, in: openTimeline, delay: 0, current: { true }) {
            crossing.show(time: 80)
        }
        await settles(crossing, to: 210)
        expect(value(crossing.visibleImage(at: 80)) == 210,
               "distant prior frame must not shadow an allowed future image")
        crossing.clear()

        let bedroom = PreviewHarness(cache: cache, key: "bedroom-replay")
        let episode = SeekPreviewWindow(duration: 3296.224, pending: false, protected: [])
        cache.store(image: recent, data: recentData, for: "bedroom-replay", time: 2023)
        for target in [2041.154, 2031.206] {
            bedroom.schedulePreview(time: target, in: episode, delay: 250, current: { true }) {
                bedroom.show(time: target)
            }
            expect(value(bedroom.visibleImage(at: target)) == 210, "resident tile ready on each TV press")
        }
        bedroom.clear()
        let cold = PreviewHarness(cache: cache, key: "bedroom-cold")
        try disk.write(oldData, mediaKey: "bedroom-cold", bucket: 1011)
        let target = 2041.154
        cold.schedulePreview(time: target, in: episode, delay: 500, current: { true }) {
            fatalError("the admitted disk tile must not need a second provider lookup")
        }
        // A read submitted after the gesture is a deterministic FIFO barrier.
        // The disk tile must be available without running the provider timer.
        _ = await read(cache, key: "bedroom-cold", time: 2022)
        expect(value(cold.visibleImage(at: target)) == 40,
               "eligible disk read starts on press even on a short TV commit window")
        cold.clear()

        var coldReads = 0
        crossing.schedulePreview(time: 90, in: openTimeline, delay: 500, current: { true }) { coldReads += 1 }
        expect(value(crossing.visibleImage(at: 90)) == 210 && coldReads == 0,
               "a TV tap should show the exact resident frame before the configured debounce")
        crossing.schedulePreview(time: 84, in: openTimeline, delay: 500, current: { true }) { coldReads += 1 }
        expect(value(crossing.visibleImage(at: 84)) == 210 && coldReads == 0,
               "a held TV scrub keeps an admitted nearby frame visible between moves")
        crossing.clear()

        try await testDurationReuse(cache: cache, disk: disk, data: oldData)
        try await testWideReplay(cache: cache, disk: disk)
        try await testHostedDrag(cache: cache, disk: disk)

        // Park the real serial worker: cancelled requests must not publish after clear or A→B→A.
        let parked = DispatchSemaphore(value: 0), resumed = DispatchSemaphore(value: 0)
        worker.ioQueue.async { parked.signal(); _ = resumed.wait(timeout: .now() + 3) }
        expect(parked.wait(timeout: .now() + 3) == .success, "worker barrier must start")
        var completions = 0
        var previous: TrickplayLocalReadLease?
        for _ in 0..<100 {
            previous?.cancel()
            let lease = TrickplayLocalReadLease(); previous = lease
            cache.imageAsync(for: "episode-a", time: 20, lease: lease) { _ in completions += 1 }
        }
        preview.clear(); preview.localCacheKey = "episode-a"; preview.show(time: 24)
        preview.clear(); preview.localCacheKey = "episode-b"; preview.show(time: 24)
        preview.clear(); preview.localCacheKey = "episode-a" // same key, different request epoch
        resumed.signal()
        _ = await read(cache, key: "episode-a", time: 20)
        expect(completions == 1, "cancelled burst only completes its newest owner")
        expect(preview.image == nil && preview.previewState == .hidden,
               "A→B→A and clear reject stale disk publications")
        let cancelled = TrickplayLocalReadLease(); cancelled.cancel()
        var called = false
        cache.imageAsync(for: "episode-a", time: 20, lease: cancelled) { _ in called = true }
        _ = await read(cache, key: "episode-a", time: 20)
        expect(!called, "already-cancelled read never publishes")
        var scanChecks = 0
        let cancelledScan = disk.nearest(mediaKey: "episode-a", targetBucket: 12, shouldContinue: {
            scanChecks += 1; return scanChecks < 3
        })
        expect(cancelledScan == nil && scanChecks == 3, "disk scan observes cancellation")
        try disk.write(oldData, mediaKey: "disk-tie", bucket: 9)
        try disk.write(recentData, mediaKey: "disk-tie", bucket: 11)
        expect(disk.nearest(mediaKey: "disk-tie", targetBucket: 10)?.bucket == 11,
               "disk-only distance ties choose the higher bucket deterministically")

        var retry = TrickplayCommunityFetchPolicy()
        expect(retry.begin(now: 0), "initial fetch is immediate")
        for tick in 1...1000 { expect(!retry.begin(now: Double(tick)), "in-flight fetch never overlaps") }
        retry.finish(now: 1, succeeded: false)
        expect(!retry.begin(now: 30), "first miss waits thirty seconds")
        expect(retry.begin(now: 31), "first retry starts exactly at its deadline")
        retry.finish(now: 32, succeeded: false)
        expect(!retry.begin(now: 151), "second retry waits two minutes")
        expect(retry.begin(now: 152), "second retry starts at its deadline")
        retry.finish(now: 153, succeeded: false)
        expect(!retry.begin(now: 10_000), "three attempts cap per-key failed requests")
        retry.reset()
        expect(retry.begin(now: 153), "admit a fresh visit")
        retry.finish(now: 153, succeeded: false, missing: true)
        expect(!retry.begin(now: 10_000), "a definitive miss is final for this playback")
        retry.reset()
        expect(retry.begin(now: 154), "new exact key resets admission")
        retry.finish(now: 155, succeeded: true)
        expect(!retry.begin(now: 20_000), "success stops clock-driven retries")
        expect(!TrickplayFetchClaim.accepts(requestEpoch: 1, requestKey: "a", currentEpoch: 3, currentKey: "a"),
               "stale same-key fetch completion cannot change retry state")
        expect(!TrickplayPreviewReadGate.accepts(requestToken: 1, requestMediaKey: "a", currentToken: 3, currentMediaKey: "a"),
               "stale same-media read cannot publish after A→B→A")
        await testAetherReuse(directory: directory)
        await testPlaybackStills(directory: directory)
        try await testAccountRestart(directory: directory)
        await testCorrectedAccountDuration(directory: directory)
        print("Trickplay actual-cache reuse/cancellation/retry: \(checks) passed")
    }
}
