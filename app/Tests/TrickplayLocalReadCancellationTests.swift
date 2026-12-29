import Foundation
import CryptoKit
import AppKit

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

    static func settles(_ preview: PreviewHarness, to expected: Int) async {
        for _ in 0..<100 {
            if value(preview.image) == expected { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        fatalError("preview did not replace its placeholder with saved frame \(expected)")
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
        expect(outside.image == nil, "successive switches must not widen the two-second window")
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

        var coldReads = 0
        crossing.schedulePreview(time: 90, in: openTimeline, delay: 500, current: { true }) { coldReads += 1 }
        expect(value(crossing.visibleImage(at: 90)) == 210 && coldReads == 0,
               "a TV tap should show the exact resident frame before the configured debounce")
        crossing.schedulePreview(time: 84, in: openTimeline, delay: 500, current: { true }) { coldReads += 1 }
        expect(value(crossing.visibleImage(at: 84)) == 210 && coldReads == 0,
               "a held TV scrub keeps an admitted nearby frame visible between moves")
        crossing.clear()

        try await testDurationReuse(cache: cache, disk: disk, data: oldData)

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
        expect(retry.begin(now: 154), "new exact key resets admission")
        retry.finish(now: 155, succeeded: true)
        expect(!retry.begin(now: 20_000), "success stops clock-driven retries")
        expect(!TrickplayFetchClaim.accepts(requestEpoch: 1, requestKey: "a", currentEpoch: 3, currentKey: "a"),
               "stale same-key fetch completion cannot change retry state")
        expect(!TrickplayPreviewReadGate.accepts(requestToken: 1, requestMediaKey: "a", currentToken: 3, currentMediaKey: "a"),
               "stale same-media read cannot publish after A→B→A")
        print("Trickplay actual-cache reuse/cancellation/retry: \(checks) passed")
    }
}
