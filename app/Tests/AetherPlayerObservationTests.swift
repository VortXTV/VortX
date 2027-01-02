internal import AetherEngine
import AppKit
import AVFoundation

private final class SplitBufferItem: AVPlayerItem, @unchecked Sendable {
    override var presentationSize: CGSize { CGSize(width: 3836, height: 1744) }
    override func currentTime() -> CMTime { CMTime(value: 8, timescale: 1) }
    override var loadedTimeRanges: [NSValue] {
        [(0, 10), (20, 500)].map { start, end in
            NSValue(timeRange: CMTimeRange(start: CMTime(value: Int64(start), timescale: 1),
                                          end: CMTime(value: Int64(end), timescale: 1)))
        }
    }
}
import Foundation
import os
import CoreAudio
import AudioToolbox

@MainActor final class Receipt<Value: Sendable> {
    var result: Value?
    var waiter: CheckedContinuation<Value,Never>?
    func record(_ value: Value) { result = value; waiter?.resume(returning: value); waiter = nil }
    func value() async -> Value {
        if let result { return result }
        return await withCheckedContinuation { waiter = $0 }
    }
}
struct Sample: Sendable { let time: Double; let settled: Bool }
@main @MainActor enum AetherPlayerObservationTests {
    static var checks = 0
    static func check(_ value: Bool, _ message: String) {
        guard value else { print("FAIL \(message)"); exit(1) }
        checks += 1; print("PASS \(message)")
    }
    static func watching(_ player: VortXAetherPlayer) -> Receipt<Sample> {
        let receipt = Receipt<Sample>()
        player.onTime = { value in receipt.record(Sample(time: value, settled: player.positionIsSettled)) }
        return receipt
    }
    static func send(_ engine: AetherEngine, _ id: UInt64, _ outcome: SeekEvent.Outcome,
                     origin: SeekEvent.Origin = .programmatic, target: Double = 120) {
        engine.send(.init(id: id, origin: origin, outcome: outcome, target: target))
    }
    static func exerciseOptionalComponents() async throws {
        let suite = "VortX.AetherTest." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            AetherEngine.builtFeatures = []
        }
        let all = AetherEngine.OptionalComponent.allCases.map(\.traitName)
        AetherEngine.builtFeatures = Set(all)
        let kit = try VortXAetherPlayer(preferences: defaults)
        kit.detectAudioLayout = { nil }
        let engine = AetherEngine.latest!
        let sample = URL(string: "https://example.invalid/demo.mkv")!
        func open(live: Bool = false) async throws {
            try await kit.load(url: sample, headers: ["X-Test": "1"], live: live, startPosition: 15,
                               autoplay: false, audioDelaySeconds: 0.35)
        }
        let full = VortXAetherFeatures(all, spatialAudio: true)
        let olderOS = VortXAetherFeatures(all, spatialAudio: false)
        let standard = VortXAetherFeatures(["DolbyVisionFelCurves", "DTSXObjectAudio"], spatialAudio: true)
        check(olderOS.audioTitle == nil && olderOS.hasCurves && olderOS.hasDualLayer,
              "pre-26 systems keep eligible video features and hide object rendering")
        check(standard.audioKey != full.audioKey && !standard.hasDualLayer,
              "DTS:X approval never enables a newly installed TrueHD decoder")
        try await open()
        let original = engine.lastOptions
        check(!original.preferDualLayerDolbyVision && original.foldsDolbyVisionFEL
              && original.objectAudioRendering == .off && !original.generatesBackgroundScrubPreviews,
              "supported curves default on without starting dual layer, spatial audio or background reads")
        check(kit.scrubEnabled && engine.scrubRequests.isEmpty && VortXAetherFeatures([]).defaultPicture == "off",
              "cache-only previews default on without background work and an absent decoder stays off")
        defaults.set("off", forKey: VortXAetherFeatures.pictureKey)
        defaults.set(false, forKey: VortXAetherFeatures.scrubKey)
        try await open()
        check(!engine.lastOptions.foldsDolbyVisionFEL && !kit.scrubEnabled, "saved Off overrides both defaults")
        _ = await kit.playbackStill(at: 30)
        check(!original.autoplay && original.httpHeaders == ["X-Test": "1"] && original.audioDelaySeconds == 0.35,
              "Aether enhancements preserve load arguments")
        defaults.set("DolbyVisionFelCurves", forKey: VortXAetherFeatures.pictureKey)
        defaults.set(true, forKey: VortXAetherFeatures.scrubKey)
        defaults.set("7.1.4", forKey: full.audioKey)
        _ = await kit.scrubImage(at: 10)
        check(engine.scrubRequests.isEmpty, "changing a preference cannot change the current load")
        try await open()
        check(engine.lastOptions.foldsDolbyVisionFEL && !engine.lastOptions.preferDualLayerDolbyVision,
              "native FEL curves and dual-layer composition are separate choices")
        if #available(macOS 26, *) {
            check(engine.lastOptions.objectAudioRendering == .render(.l714) && engine.lastOptions.rendersDTSXObjectAudio,
                  "the chosen speaker layout reaches the compiled object renderers")
        } else {
            check(engine.lastOptions.objectAudioRendering == .off, "old OS ignores persisted audio opt-in")
        }
        check(engine.scrubRequests.isEmpty, "an enabled scrub setting never starts an eager decode")
        engine.supportsCacheBackedStills = false
        _ = await kit.scrubImage(at: 20)
        engine.supportsCacheBackedStills = true
        _ = await kit.scrubImage(at: .nan)
        _ = await kit.scrubImage(at: 21)
        check(engine.scrubRequests == [21], "only a valid, cache-backed request reaches the decoder")
        defaults.set("DualLayerDolbyVision", forKey: VortXAetherFeatures.pictureKey)
        defaults.set("not a speaker layout", forKey: full.audioKey)
        try await open()
        check(engine.lastOptions.preferDualLayerDolbyVision && !engine.lastOptions.foldsDolbyVisionFEL
              && engine.lastOptions.objectAudioRendering == .off, "full FEL is explicit and corrupt layouts fail closed")
        _ = await kit.playbackStill(at: 60)
        check(engine.scrubRequests == [21] && engine.stillReleases == 0, "dual-layer playback never leases a second decoder")
        try await open(live: true)
        _ = await kit.scrubImage(at: 22)
        check(!engine.lastOptions.preferDualLayerDolbyVision && !engine.lastOptions.foldsDolbyVisionFEL
              && engine.lastOptions.objectAudioRendering == .off && engine.scrubRequests == [21],
              "on-demand options do not alter live playback")
        AetherEngine.builtFeatures = ["DTSXObjectAudio", "DolbyVisionFelCurves"]
        defaults.set("5.1.2", forKey: standard.audioKey)
        try await open()
        _ = await kit.scrubImage(at: 23)
        check(!engine.lastOptions.preferDualLayerDolbyVision && engine.lastOptions.foldsDolbyVisionFEL
              && engine.scrubRequests == [21], "a saved dual-layer choice uses available curves on a standard build")
        check(defaults.string(forKey: VortXAetherFeatures.pictureKey) == VortXAetherFeatures.dual,
              "the fallback never rewrites the choice for a future capable kit")
        defaults.set("off", forKey: VortXAetherFeatures.pictureKey)
        try await open()
        check(!engine.lastOptions.preferDualLayerDolbyVision && !engine.lastOptions.foldsDolbyVisionFEL,
              "an explicit off stays off when curves are available")
        if #available(macOS 26, *) {
            check(engine.lastOptions.objectAudioRendering == .render(.l512), "a DTS:X-only build can render heights")
        }
        AetherEngine.builtFeatures = []
        defaults.set(VortXAetherFeatures.dual, forKey: VortXAetherFeatures.pictureKey)
        try await open()
        check(!engine.lastOptions.preferDualLayerDolbyVision && !engine.lastOptions.foldsDolbyVisionFEL,
              "no picture components means no profile 7 processing")
        check(engine.lastOptions.objectAudioRendering == .off, "a build without spatial traits cannot enable them")
        AetherEngine.builtFeatures = Set(all)
        defaults.set(VortXAetherFeatures.curves, forKey: VortXAetherFeatures.pictureKey)
        try await open()
        engine.liveTelemetry = LiveTelemetry(drops: 0)
        _ = await kit.playbackStill(at: 60)
        check(engine.scrubRequests == [21, 60] && engine.stillReleases == 1, "a miss still closes the playback decoder")
        engine.liveTelemetry = LiveTelemetry(drops: 1)
        try await Task.sleep(for: .milliseconds(2200))
        _ = await kit.playbackStill(at: 90)
        check(engine.scrubRequests == [21, 60], "frame drops after a still pause background work")
        try await open()
        kit.suspendPlaybackStills()
        _ = await kit.playbackStill(at: 120)
        _ = await kit.scrubImage(at: 121)
        check(engine.scrubRequests == [21, 60, 121], "memory pressure disables periodic work but preserves a drag")
        defaults.set(VortXAetherFeatures.dual, forKey: VortXAetherFeatures.pictureKey)
        try await open()
        engine.sourceDVProfile = 7
        engine.videoRoute = "software"
        _ = await kit.playbackStill(at: 130)
        check(engine.scrubRequests.last == 121, "a possible dual decode remains protected")
        engine.videoRoute = "loopback"
        _ = await kit.playbackStill(at: 140)
        engine.sourceDVProfile = nil
        _ = await kit.playbackStill(at: 170)
        check(engine.scrubRequests.suffix(2) == [140, 170], "a saved dual preference does not disable native stills")
        engine.videoRoute = "software"
        engine.sourceVideoFormat = .sdr
        engine.hasFirstFrameReadyForDisplay = false
        _ = await kit.playbackStill(at: 200)
        engine.hasFirstFrameReadyForDisplay = true
        engine.sourceVideoFormat = .dolbyVision
        _ = await kit.playbackStill(at: 230)
        engine.sourceDVProfile = 5
        _ = await kit.playbackStill(at: 260)
        check(engine.scrubRequests.last == 170, "unsettled or potentially corrected Dolby Vision stays protected")
        engine.sourceVideoFormat = .hdr10
        engine.sourceDVProfile = nil
        _ = await kit.playbackStill(at: 290)
        engine.sourceVideoFormat = .sdr
        _ = await kit.playbackStill(at: 320)
        check(engine.scrubRequests.suffix(2) == [290, 320], "ordinary software-route HDR and SDR keep saving previews")
    }

    static func exerciseAudioRoutes() async throws {
        let bed = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
                   kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        let rear = [kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight]
        let wide = [kAudioChannelLabel_LeftWide, kAudioChannelLabel_RightWide]
        let middle = [kAudioChannelLabel_LeftTopMiddle, kAudioChannelLabel_RightTopMiddle]
        let frontBack = [kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight,
                         kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_RightTopRear]
        let cases: [(SpatialSpeakerLayout, [AudioChannelLabel])] = [
            (.l512, bed + middle), (.l514, bed + frontBack), (.l712, bed + rear + middle),
            (.l714, bed + rear + frontBack), (.l916, bed + rear + wide + middle + frontBack)
        ]
        func tagged(_ tag: AudioChannelLayoutTag) -> SpatialSpeakerLayout? {
            VortXAetherAudioRoute.preferredLayout { output, size in
                output.pointee.mChannelLayoutTag = tag
                output.pointee.mNumberChannelDescriptions = 0
                size = 12
                return noErr
            }
        }
        for (layout, labels) in cases {
            check(VortXAetherAudioRoute.match(labels: labels.reversed()) == layout,
                  "auto matches \(layout.rawValue) from positions in any order")
            check(tagged(layout.channelLayoutTag) == layout,
                  "auto accepts preferred \(layout.rawValue) macOS layout")
        }
        for labels in [[], bed + rear, bed + middle + middle, bed + wide, bed + [0, 0]] {
            check(VortXAetherAudioRoute.match(labels: labels) == nil,
                  "missing, duplicate, unknown and non-height labels cannot select heights by count")
        }
        let descriptions = (bed + rear + middle).map { label in
            var item = AudioChannelDescription()
            item.mChannelLabel = label
            return item
        }
        let source = ManagedAudioChannelLayout(channelDescriptions: descriptions)
        let reported = VortXAetherAudioRoute.preferredLayout { output, size in
            size = UInt32(source.sizeInBytes)
            source.withUnsafePointer { input in
                UnsafeMutableRawPointer(output).copyMemory(from: input, byteCount: Int(size))
            }
            return noErr
        }
        check(reported == .l712, "macOS explicit positions work without a named layout")
        let truncated = VortXAetherAudioRoute.preferredLayout { output, size in
            output.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
            output.pointee.mNumberChannelDescriptions = 10
            size = 12
            return noErr
        }
        check(truncated == nil, "incomplete speaker descriptions are rejected before reading labels")
        check(tagged(kAudioChannelLayoutTag_MPEG_7_1_A) == nil,
              "macOS 7.1 is not 5.1.2")

        guard #available(macOS 26, *) else { return }
        let suite = "VortX.AetherTest." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            AetherEngine.builtFeatures = []
        }
        AetherEngine.builtFeatures = ["TrueHDObjectAudio", "DTSXObjectAudio"]
        let key = VortXAetherFeatures(VortXAetherPlayer.builtFeatures).audioKey
        let kit = try VortXAetherPlayer(preferences: defaults)
        let engine = AetherEngine.latest!
        func open(live: Bool = false) async throws {
            try await kit.load(url: URL(string: "https://example.invalid/route")!, headers: nil, live: live, startPosition: nil)
        }
        var reads = 0
        kit.detectAudioLayout = { reads += 1; return .l514 }
        try await open()
        check(engine.lastOptions.objectAudioRendering == .render(.l514) && engine.lastOptions.rendersDTSXObjectAudio,
              "unset preferences use the reported layout for both enabled codecs")
        defaults.set("auto", forKey: key)
        kit.detectAudioLayout = { reads += 1; return nil }
        try await open()
        check(engine.lastOptions.objectAudioRendering == .off, "a new unknown route cannot reuse the previous room")
        kit.detectAudioLayout = { reads += 1; return .l712 }
        try await open()
        check(engine.lastOptions.objectAudioRendering == .render(.l712), "Auto tracks a route change on the next load")
        try await open(live: true)
        defaults.set("off", forKey: key)
        try await open()
        check(reads == 3 && engine.lastOptions.objectAudioRendering == .off, "live and explicit Off skip route checks")
        defaults.set(["7.1.4"], forKey: key)
        try await open()
        check(reads == 3 && engine.lastOptions.objectAudioRendering == .off, "invalid setting types do not enable Auto")
        defaults.set("7.1.4", forKey: key)
        try await open()
        check(reads == 3 && engine.lastOptions.objectAudioRendering == .render(.l714), "manual layouts always win")
        AetherEngine.builtFeatures = ["TrueHDObjectAudio"]
        try await open()
        check(engine.lastOptions.objectAudioRendering == .render(.l712) && !engine.lastOptions.rendersDTSXObjectAudio,
              "TrueHD-only automatic selection does not enable DTS:X")
        AetherEngine.builtFeatures = ["DTSXObjectAudio"]
        try await open()
        check(engine.lastOptions.objectAudioRendering == .render(.l712) && engine.lastOptions.rendersDTSXObjectAudio,
              "DTS:X-only kits use Auto without requiring the TrueHD decoder")
        // A private route can expire while speaker discovery is suspended, without a stop.
        var admitted = true
        kit.detectAudioLayout = { admitted = false; return .l916 }
        do {
            try await kit.load(url: URL(string: "https://example.invalid/expired")!, headers: nil, live: false,
                               startPosition: nil, admission: { admitted })
            check(false, "an expired route reached the decoder")
        } catch is CancellationError {
            check(!admitted && engine.lastOptions.objectAudioRendering == .render(.l712),
                  "revocation during speaker detection prevents an engine load")
        }
        kit.detectAudioLayout = { [weak kit] in kit?.stop(); return .l916 }
        defer { kit.detectAudioLayout = { nil } }
        do {
            try await open()
            check(false, "a stopped audio query must not open a new session")
        } catch is CancellationError {
            check(engine.lastOptions.objectAudioRendering == .render(.l712), "a late result cannot restart stopped playback")
        }
    }

    static func cachePolicy() {
        typealias Policy = VortXAetherCachePolicy
        func plan(_ bytes: Int64? = 711_000_000, seconds: Double? = 1380,
                  free: Int64? = 20_000_000_000, direct: Bool = true,
                  unmetered: Bool = true,
                  disc: Bool = false, dual: Bool = false, flag: Bool = false,
                  model: String? = nil) -> Policy.Plan? {
            return Policy.plan(directVOD: direct, unmetered: unmetered,
                               freeBytes: free, rowBytes: bytes, rowSeconds: seconds,
                               isUHDDisc: disc, dualLayer: dual, dualDiskEnabled: flag, machine: model)
        }
        let ordinary = Policy.Plan(segments: 2700, bytes: 4_000_000_000,
                                   reserve: 1_000_000_000, diskPackets: true)
        check(plan() == ordinary, "711 MB 23 minute episode")
        check(ordinary.writeFloor == 250_000_000 && ordinary.reserve == 1_000_000_000,
              "write floor tolerates a transient staged segment while the plan reserves 1 GB")
        check(plan(model: "AppleTV14,1") == ordinary, "recent Apple TV allows small disk packet reads")
        for model in ["AppleTV6,2", "AppleTV11,1", "AppleTV14,0", "AppleTV14,1x", ""] {
            check(plan(model: model)?.diskPackets == false, "older or unidentified Apple TV keeps automatic packets")
        }
        check(plan(free: .max) == ordinary, "no overflow on a large volume")
        check(plan(free: 8_000_000_000)?.bytes == 2_000_000_000, "quarter")
        check(plan(free: 1_100_000_000)?.bytes == 100_000_000, "leave 1 GB")
        for free: Int64? in [nil, -1, 0, 1000, 1_000_000_000, 1_000_000_001] {
            check(plan(free: free) == nil, "insufficient or unknown capacity")
        }
        check(plan(direct: false) == nil, "skip non-feature loads")
        check(plan(unmetered: false) == nil, "restricted network")
        check(plan(unmetered: false, dual: true, flag: true, model: "AppleTV14,1") == nil,
              "dual does not outrank network")
        check(plan(6_900_000_000)?.diskPackets == true, "exact 40 Mbit/s")
        check(plan(6_900_000_001)?.diskPackets == false, "one byte over threshold")
        for bytes: Int64? in [nil, -1, 0, .max] {
            check(plan(bytes)?.diskPackets == false, "unknown or high uses automatic")
        }
        for seconds: Double? in [nil, -1, 0, .nan, .infinity, -.infinity] {
            check(plan(seconds: seconds)?.diskPackets == false, "bad row duration")
        }
        check(plan(disc: true)?.diskPackets == false, "UHD disc stays automatic")
        check(plan(20_000_000_000, flag: true, model: "AppleTV14,1")?.diskPackets == false,
              "TV capability and flag do not imply dual content")
        let dual = Policy.Plan(segments: 20, bytes: 2 << 30, reserve: 1_000_000_000, diskPackets: true)
        check(dual.budgetOverride == nil, "dual disk uses the SDK limit when the volume has room")
        check(plan(free: 1_100_000_000, dual: true, flag: true, model: "AppleTV14,1")?.budgetOverride == 100_000_000,
              "low space overrides the SDK limit for dual disk")
        for model in ["AppleTV14,1", "AppleTV14,2", "AppleTV15,1", "AppleTV20,1"] {
            check(plan(19_000_000_000, disc: true, dual: true, flag: true, model: model) == dual,
                  "verified dual-layer exception on \(model)")
            check(plan(dual: true, flag: false, model: model)?.diskPackets == false,
                  "off means automatic even for small dual rows")
        }
        for model: String? in [nil, "", "AppleTV11,1", "AppleTV14,0", "AppleTV14,1b",
                               "AppleTV14", "iPhone14,1", "AppleTV014,1", "AppleTV14,1,1"] {
            check(plan(dual: true, flag: true, model: model)?.diskPackets == false,
                  "unsupported or unknown hardware")
        }
        check(plan(free: 2_000_000_000, dual: true, flag: true, model: "AppleTV14,1")?.bytes == 500_000_000,
              "dual still leaves headroom")
        func sample(_ time: Double = 780, seek: Bool = false, loopback: Double? = nil,
                    ranges: [ClosedRange<Double>] = [], bytes: Int64? = nil) -> Policy.Reading? {
            Policy.reading(now: time, seeking: seek, loopbackEnd: loopback, ranges: ranges, cachedBytes: bytes)
        }
        let ranges = [960.0...1380, 700...820, 400...640]
        check(sample(loopback: 1380, ranges: ranges)?.ahead == 600, "loopback engine frontier")
        check(sample(loopback: 1380, ranges: ranges)?.cached == 700...820, "independent cache range")
        check(sample(ranges: ranges)?.ahead == 40, "software range contains current time")
        check(sample(840, ranges: ranges) == nil, "in a hole")
        check(sample(820, ranges: ranges) == nil, "exact end is not forward coverage")
        check(sample(960, ranges: ranges)?.ahead == 420, "at next start")
        check(sample() == nil, "software without coverage or bytes")
        check(sample(bytes: 1234) == .init(ahead: nil, cached: nil, residentBytes: 1234),
              "unknown packet time still has bytes")
        check(sample(840, ranges: ranges, bytes: 1234)?.ahead == nil, "bytes do not imply seconds")
        check(sample(bytes: 0) == nil && sample(bytes: -1) == nil, "no telemetry")
        check(sample(seek: true, loopback: 1380, ranges: ranges, bytes: 1234) == nil, "during seek")
        check(sample(ranges: [0...Double.infinity, -5...999]) == nil, "reject invalid spans")
        for t in [-1, Double.infinity, .nan] {
            check(sample(t, loopback: 1380, ranges: ranges, bytes: 1234) == nil, "invalid clock")
            check(sample(loopback: t) == nil, "invalid loopback frontier")
        }
    }

    static func logFields() {
        typealias Filter = VortXAetherLogFilter
        let cpu = "[AetherEngine] cpuprobe t=30s cpu=122% main=9.8% threads=60 top=private.invalid:74 engine/12345:29"
        let memory = "[AetherEngine] memprobe t=60s rss=412MB vmFoo=secret.invalid avioFetchedMB=900 cacheCount=0 cacheMB=0 pumpWinMB=35 pumpAheadMB=22 pumpParked=1 pumpFetchedMB=1024 swFrames=2034 swAhead=0.21s swDropped=12/2033 swDelay=0.09s audioTracks=1"
        let gpu = "[DualLayerVideoDecoder] compose stalled: no GPU slot for 4 waits of 40 ms; sending frames as the base layer until the GPU frees one"
        let seek = "[SWHost] packet cache seek generation=33255 result=hit target_s=71.000 resident_bytes=524288"
        let exhausted = "[SWHost] audio lead exhausted (-0.02s); pausing clock for rebuffer"
        let resume = "[SWHost] rebuffered to 0.80s audio lead; resuming clock"
        let starvation = "[SWReadAhead] consumer starved: waits=77 blocked=32.04s reservoir=0.1s qos=private.invalid"
        let flags = "[SWCacheCoverage] flags=128"
        let clear = "[SWCacheCoverage] flags=0"
        let expected: [(String, Bool, String)] = [
            (memory, true, "memory elapsed_s=60 rss_mib=412 sw_dropped=12 sw_total=2033 decoded_s=0.21 delay_s=0.09 reader_ahead_mib=22 reader_parked=1"),
            (cpu, true, "cpu elapsed_s=30 process_pct=122 main_pct=9.8"),
            ("[AetherEngine] memprobe t=30s rss=37MB cacheMB=222 swDropped=2/33bad swAhead=nan ", true, "memory elapsed_s=30 rss_mib=37"),
            (flags, false, "coverage flags=128 audio_empty=1 video_empty=0"),
            (clear, false, "coverage flags=0 audio_empty=0 video_empty=0"),
            ("[SWCacheCoverage] flags=8192", false, "coverage flags=8192 audio_empty=0 video_empty=1"),
            ("[SWCacheCoverage] flags=8320", false, "coverage flags=8320 audio_empty=1 video_empty=1"),
            (exhausted, false, "lead_exhausted lead_s=-0.02"),
            (resume, false, "rebuffered lead_s=0.80"),
            ("[SWHost] rebuffered: resuming clock (lead=0.90s ahead=1.50s)", false, "live_rebuffered lead_s=0.90 ahead_s=1.50"),
            ("[SWHost] packet cache in memory: forward 96 MB, history 128 MB", false, "packet_memory forward_mib=96 history_mib=128"),
            ("[SWHost] packet cache unavailable; retaining direct playback", false, "packet_unavailable"),
            (seek, false, "packet_seek hit=1 resident_bytes=524288"),
            (seek.replacingOccurrences(of: "hit", with: "miss"), false, "packet_seek hit=0 resident_bytes=524288"),
            ("[SWHost] packet cache seek generation=22 result=error", false, "packet_seek_error"),
            (gpu, false, "compose_stalled waits=4 slice_ms=40"),
            ("[DualLayerVideoDecoder] compose stalled for good (5 stalls without 8 healthy compositions between); reporting a fatal decode error", false, "compose_fatal"),
            ("[DualLayerVideoDecoder] compose stalled for good (91 frames sent as the base layer without a free GPU slot); reporting a fatal decode error", false, "compose_fatal"),
            (starvation, false, "starved waits=77 blocked_s=32.04 reservoir_s=0.1"),
            (starvation.replacingOccurrences(of: "0.1s", with: "n/as"), false, "starved waits=77 blocked_s=32.04")
        ]
        for (raw, engine, want) in expected {
            check(Filter.event(raw, engine: engine) == want, "approved shape")
            check(Filter.event(raw, engine: !engine) == nil, "wrong category")
        }
        let rejected = [
            "", "untrusted " + flags, flags + "\n" + flags, flags + "\r", flags + " private.invalid",
            "[SWCacheCoverage] flags=16384", "[SWCacheCoverage] flags=-3", "[SWCacheCoverage] flags=1e4",
            "[SWCacheCoverage] flags=1\u{FE0F}", "[SWCacheCoverage] flags=１２８",
            "[SWHost] demux read failed: private.invalid",
            "[SWHost] packet cache seek generation=1 result=address target_s=1.000 resident_bytes=0",
            exhausted.replacingOccurrences(of: "-0.02", with: "nan"),
            "[DualLayerVideoDecoder] compose stalled for good (private.invalid); reporting a fatal decode error",
            "[SWHost] packet cache in memory: forward 96 GB, history 128 MB",
            seek + " owner=999", "[AetherEngine] cpuprobe t=30s cpu=NaN% main=5% threads=2 top=private.invalid",
            "[AetherEngine] memprobe t=30s rss=12MB " + String(repeating: "x", count: 4096),
            "[AetherEngine] memprobe t=30s rss=12MB private.invalid\n swDropped=1/2 ",
            "[SWCache] seek audio restart target_s=123.456", gpu + " url=private.invalid"
        ]
        for raw in rejected {
            check(Filter.event(raw, engine: true) == nil && Filter.event(raw, engine: false) == nil, "nonapproved payload")
        }
        var gate = Filter()
        check(gate.admit("lead_exhausted lead_s=-0.01", at: 20), "first")
        check(!gate.admit("lead_exhausted lead_s=0.00", at: 19), "clock skew")
        check(!gate.admit("lead_exhausted lead_s=0.32", at: 1_000_000_019), "rate limit")
        check(gate.admit("rebuffered lead_s=0.32", at: 22), "independent events")
        check(gate.admit("lead_exhausted lead_s=0.32", at: 1_000_000_020), "one second")
        check(gate.admit("coverage flags=128 audio_empty=1 video_empty=0", at: 5) &&
              gate.admit("coverage flags=0 audio_empty=0 video_empty=0", at: 6), "empty then clear")
    }

    static func main() async throws {
        cachePolicy()
        logFields()
        try await DualLayerCase.run()
        AetherEngine.builtFeatures = []
        try await exerciseOptionalComponents()
        try await exerciseAudioRoutes()
        let player = try VortXAetherPlayer(); let engine = AetherEngine.latest!
        do {
            engine.sourceContainerFormat = "matroska,webm"; engine.sourceVideoCodecName = "av1"
            engine.decodedVideoFormat = DecodedVideoFormat(); engine.liveTelemetry = LiveTelemetry(drops: 3)
            engine.audioTracks = [TrackInfo(id: 0, name: "private")]; engine.activeAudioTrackIndex = 0
            let readings = player.playbackReadings
            check(readings["videoCodec"] as? String == "av1" && readings["container"] as? String == "matroska,webm"
                && readings["pixelBuffer"] as? String == "x420" && readings["dropped"] as? Int == 3,
                "kit exposes source, decoder buffer and live dropped-frame telemetry")
            check(readings["audioID"] as? Int == 0 && readings["sampleRate"] as? Int == 48000
                && !String(describing: readings).contains("private"), "selected audio facts omit track names")
            let item = SplitBufferItem(asset: AVMutableComposition())
            engine.currentAVPlayerItem = item
            engine.currentAVPlayer = AVPlayer(playerItem: item)
            engine.videoRoute = "loopback"
            engine.nativeSubtitleRenditionsServed = true
            engine.sourceVideoFormat = .dolbyVision
            engine.videoFormat = .sdr
            engine.dynamicRangeState = .unconfirmedSent(.dolbyVision)
            item.appliesPerFrameHDRDisplayMetadata = true
            let pending = player.playbackReadings
            item.appliesPerFrameHDRDisplayMetadata = false
            check(pending["perFrameHDR"] as? Bool == true && player.playbackReadings["perFrameHDR"] as? Bool == false,
                "per-frame HDR metadata tracks the mounted AVPlayer item")
            check(player.videoFormat == "dolbyVision" && player.videoDynamicRange == "unknown"
                && !player.isDolbyVisionPresented && pending["rangeConfirmed"] as? Bool == false,
                "an unconfirmed Dolby Vision request is neither confirmed output nor an SDR fallback")
            check(pending["servesMaster"] as? Bool == true && pending["presentationWidth"] as? Int == 3836
                && pending["presentationHeight"] as? Int == 1744 && player.videoWidth == 1920,
                "an attached native item reports its presentation dimensions separately from the source")
            engine.dynamicRangeState = .confirmed(.dolbyVision)
            check(player.videoDynamicRange == "dolbyVision" && player.isDolbyVisionPresented
                && player.playbackReadings["rangeConfirmed"] as? Bool == true,
                "late display confirmation supersedes the initial SDR clamp")
            engine.nativeSubtitleRenditionsServed = false
            engine.videoFormat = .dolbyVision
            engine.dynamicRangeState = .confirmed(.hdr10)
            check(player.videoFormat == "hdr10" && !player.isDolbyVisionPresented && player.videoDynamicRange == "pq"
                && player.sourceVideoFormat == "dolbyVision" && player.playbackReadings["servesMaster"] as? Bool == false,
                "a Dolby Vision title can fall back to the HDR base layer after the load")
            engine.isSeeking = true
            check(player.playbackReadings["presentationWidth"] == nil && player.playbackReadings["servesMaster"] == nil
                && player.playbackReadings["perFrameHDR"] == nil,
                "a seek hides the previous item's presentation and playlist")
            engine.isSeeking = false
            engine.videoRoute = "software"
            engine.softwareDisplaySize = CGSize(width: 1280, height: 720)
            check(player.playbackReadings["presentationWidth"] as? Int == 1280
                && player.playbackReadings["servesMaster"] == nil
                && player.playbackReadings["perFrameHDR"] == nil, "a retiring AVPlayer item cannot replace the software display size")
            engine.clock.currentTime = 8
            engine.clock.bufferedPosition = 8.1
            engine.residentRanges = [0...48, 50...500]
            check(player.playbackReadings["contiguousBuffer"] as? Double == 40,
                  "packet coverage outranks decoded frames without crossing a gap")
            engine.residentRanges = [50...500]
            engine.liveTelemetry?.cachedBytes = 152_000
            check(player.playbackReadings["contiguousBuffer"] == nil && player.playbackReadings["cachedBytes"] as? Int64 == 152_000,
                  "stored bytes do not claim playable time")
            engine.softwareDisplaySize = nil; engine.videoRoute = "loopback"
            engine.clock.bufferedPosition = 308
            engine.residentRanges = [0...308, 400...450]
            check(player.playbackReadings["contiguousBuffer"] as? Double == 300,
                  "remux reports its upstream store, not the AVPlayer client's two seconds")
            engine.videoRoute = "remoteBypass"
            engine.liveTelemetry?.forwardBufferSeconds = 492
            check(player.playbackReadings["contiguousBuffer"] as? Double == 2
                && player.playbackReadings["forwardBuffer"] == nil, "future islands cannot inflate the native buffer")
            let bounded = player.playbackReadings
            check(bounded["bufferStart"] as? Double == 0 && bounded["bufferEnd"] as? Double == 10 &&
                  bounded["inputBytes"] == nil, "only the current range is measured and missing access events stay unknown")
            engine.liveTelemetry?.networkTransferredBytes = 4_000
            engine.liveTelemetry?.demuxerBytesFetched = 12_000
            engine.liveTelemetry?.networkThroughputMbps = 12
            engine.liveTelemetry?.softwareCacheSourceEpoch = 3
            engine.liveTelemetry?.accumulatedFrameDelaySeconds = 0.25
            let rates = player.playbackReadings
            check(rates["inputBytes"] as? Int64 == 4_000 && rates["sourceBytes"] as? Int64 == 12_000 &&
                  rates["transferMbps"] as? Double == 12 && rates["sourceEpoch"] as? UInt64 == 3 &&
                  rates["frameDelay"] as? Double == 0.25, "consumer, source and rendering counters remain distinct")
            engine.videoRoute = "loopback"
            engine.currentAVPlayer?.replaceCurrentItem(with: nil)
            check(player.playbackReadings["contiguousBuffer"] == nil && player.playbackReadings["presentationWidth"] == nil
                && player.playbackReadings["servesMaster"] == nil
                && player.playbackReadings["perFrameHDR"] == nil, "a stale native item publishes no buffer or picture telemetry")
            engine.currentAVPlayer = nil; engine.currentAVPlayerItem = nil
            engine.residentRanges = []
            engine.videoRoute = "software"
            engine.softwareDisplaySize = CGSize(width: CGFloat.infinity, height: 720)
            check(player.playbackReadings["presentationWidth"] == nil && player.playbackReadings["presentationHeight"] == nil,
                "invalid presentation dimensions are not reported")
            engine.softwareDisplaySize = nil
            engine.softwareHostFramesEnqueued = 8
            check(player.playbackReadings["queuedFrames"] as? Int == 8,
                  "the sample buffer route reports only the queue counter")
            engine.videoRoute = "synthetic"
            check(player.playbackReadings["queuedFrames"] == nil, "native video cannot inherit a queue counter")
            engine.activeAudioTrackIndex = 99; engine.liveTelemetry = nil; engine.decodedVideoFormat = nil
            check(player.playbackReadings["sampleRate"] == nil && player.playbackReadings["dropped"] == nil
                && player.playbackReadings["pixelBuffer"] == nil, "lost selection and unavailable samples clear")
            engine.activeAudioTrackIndex = nil; engine.audioTracks = []
        }
        var observed: [(UInt64, VortXAetherSeekPhase, Double, Double)] = []
        player.onSeekEvent = { observed.append(($0, $1, $2, $3)) }
        do {
            // The app decides whether playback continues in the background; the wrapper hands that choice
            // to the engine unchanged and leaves the engine default alone until told.
            check(engine.backgroundPlaybackEnabled && player.keepsPlayingInBackground,
                  "wrapper starts from the engine's own background default")
            player.keepsPlayingInBackground = false
            check(!engine.backgroundPlaybackEnabled, "an off background choice reaches the engine")
            player.keepsPlayingInBackground = true
            check(engine.backgroundPlaybackEnabled, "an on background choice reaches the engine")
        }
        do {
            let read = watching(player)
            engine.state = .playing; engine.hasFirstFrameReadyForDisplay = true; engine.clock.currentTime = 12
            let sample = await read.value()
            check(sample.time == 12 && sample.settled, "normal displayed playback publishes settled clock")
        }
        do {
            let read = watching(player)
            engine.clock.currentTime = 120 // Exact upstream deferred-seek ordering: target FIRST.
            check(read.result == nil, "willSet clock cannot synchronously claim an optimistic target")
            send(engine, 1, .began, origin: .deferred); engine.isSeeking = true
            let sample = await read.value()
            check(sample.time == 120 && !sample.settled, "deferred target remains unsettled after seek event catches up")
        }
        do {
            let read = watching(player)
            engine.isSeeking = false; send(engine, 1, .stalled, origin: .deferred)
            check(!(await read.value()).settled, "stalled false seek level never proves a physical landing")
        }
        do {
            let read = watching(player)
            send(engine, 99, .rejected(.liveWithoutDVR))
            check(!(await read.value()).settled, "unrelated rejection preserves outstanding stalled uncertainty")
        }
        do {
            let read = watching(player)
            engine.state = .paused
            send(engine, 1, .landed(renderedTime: 118), origin: .deferred)
            let sample = await read.value()
            check(sample.time == 118 && sample.settled, "late paused landing publishes measured seek-axis position without another clock tick")
        }
        do {
            let read = watching(player)
            send(engine, 2, .began); engine.clock.currentTime = 200
            send(engine, 2, .superseded)
            check(!(await read.value()).settled, "supersession without a landing stays unsettled")
        }
        do {
            let read = watching(player)
            send(engine, 100, .rejected(.sourceNotSeekable))
            check(!(await read.value()).settled, "generic superseded then rejected cannot launder the old target")
        }
        do {
            let read = watching(player)
            send(engine, 3, .began); engine.clock.currentTime = 300; engine.isSeeking = true
            _ = await read.value()
            let next = watching(player)
            send(engine, 2, .landed(renderedTime: 200))
            engine.clock.currentTime = 301
            check(!(await next.value()).settled, "late predecessor landing cannot settle a successor seek")
        }
        do {
            let read = watching(player)
            engine.isSeeking = false; send(engine, 3, .landed(renderedTime: 302))
            let sample = await read.value()
            check(sample.time == 302 && sample.settled, "current seek's own landing restores settlement")
            check(observed.last?.0 == 3 && observed.last?.1 == .landed && observed.last?.3 == 302
                && !observed.contains(where: { $0.0 == 2 && $0.1 == .landed }),
                "observations use rendered time with a matching SDK receipt")
        }
        do {
            let read = watching(player)
            engine.state = .loading; engine.hasFirstFrameReadyForDisplay = false; engine.clock.currentTime = 500
            engine.state = .playing
            check(!(await read.value()).settled, "same-token internal reload loses first-frame authority")
            let shown = watching(player); engine.hasFirstFrameReadyForDisplay = true
            check((await shown.value()).settled, "internal reload's actual new first frame restores ordinary clock")
        }
        do {
            let read = watching(player)
            send(engine, 4, .began, origin: .deferred); engine.clock.currentTime = 600
            send(engine, 4, .superseded, origin: .deferred)
            send(engine, 101, .rejected(.sourceNotSeekable))
            check(!(await read.value()).settled, "deferred rejection without restored clock still fails closed")
        }
        do {
            let read = watching(player)
            send(engine, 5, .began, origin: .deferred); engine.clock.currentTime = 700
            send(engine, 5, .superseded, origin: .deferred)
            engine.clock.currentTime = 501 // 7.53.0 and later restore nativeHost.currentTime/sourceTime here.
            send(engine, 102, .rejected(.sourceNotSeekable))
            let sample = await read.value()
            check(sample.time == 501 && sample.settled, "forward-only deferred refusal accepts only its explicitly restored physical clock")
        }
        do {
            let read = watching(player)
            send(engine, 6, .began, origin: .deferred); engine.clock.currentTime = 800
            send(engine, 6, .superseded, origin: .deferred)
            _ = await read.value()
            let later = watching(player)
            engine.clock.currentTime = 502; send(engine, 103, .rejected(.sourceNotSeekable))
            check(!(await later.value()).settled, "later unrelated clock and rejection cannot reuse expired deferred-restoration evidence")
        }
        do {
            let read = Receipt<[String]>()
            player.onTracksChanged = { read.record(player.audioTracks.map(\.title)) }
            engine.audioTracks = [TrackInfo(id: 1, name: "Current audio")]
            check(read.result == nil, "track inventory never reads inside willSet")
            check(await read.value() == ["Current audio"], "actual wrapper callback reads newly stored inventory")
        }
        do {
            let retired = Receipt<Bool>()
            player.onTime = { _ in retired.record(true) }
            player.onTracksChanged = { retired.record(true) }
            engine.clock.currentTime = 999
            engine.audioTracks = [TrackInfo(id: 9, name: "Retired audio")]
            player.stop()
            // Negative asynchronous check: let already-ready actor tasks drain.
            // There are no I/O jobs or engine timers in this test-only module.
            try await Task.sleep(for: .milliseconds(10))
            check(retired.result == nil, "queued predecessor clock and inventory do not publish after synchronous stop")
            let source = URL(string: "https://example.invalid/retry")!
            try await player.load(url: source, headers: nil, live: false, startPosition: nil, audioDelaySeconds: -0.4)
            check(engine.audioDelaySeconds == -0.4 && player.requestedAudioDelaySeconds == -0.4,
                  "a retry carries the requested offset into the opening options")
            try await player.load(url: URL(string: "https://example.invalid/new")!, headers: nil,
                                  live: false, startPosition: nil)
            check(player.requestedAudioDelaySeconds == 0, "the next load starts with fresh audio timing")
            let time = watching(player)
            let tracks = Receipt<[String]>()
            player.onTracksChanged = { tracks.record(player.audioTracks.map(\.title)) }
            engine.state = .playing; engine.hasFirstFrameReadyForDisplay = true
            engine.clock.currentTime = 42
            engine.audioTracks = [TrackInfo(id: 10, name: "Successor audio")]
            let next = await time.value()
            let nextTracks = await tracks.value()
            check(next.time == 42 && next.settled && nextTracks == ["Successor audio"],
                  "new session retains its own clock and inventory after predecessor retirement")
        }
        do {
            engine.subtitleTracks = [TrackInfo(id: 7, name: "Embedded English")]
            player.selectSubtitleTrack(id: 7)
            check(engine.activeSubtitleTrackIndex == 7 && player.activeSubtitleTrackID == 7,
                  "upstream TrackInfo stream id passes unchanged through embedded text selection")
            var text: String?
            player.onSubtitleText = { text = $0 }
            engine.clock.sourceTime = 3
            engine.subtitleCues = [SubtitleCue(id: 900, startTime: 2, endTime: 4, body: .text("Embedded text"))]
            check(text == "Embedded text", "actual wrapper publishes active embedded text cue")
            engine.subtitleCues = [SubtitleCue(id: 902, startTime: 2, endTime: 4,
                body: .text(#"{\an8}Hello {there}{\i0}{\p1}m 0 0{\c&HFF&}l 3 4{\p0}\NNext\hline"#))]
            check(text == "Hello {there}\nNext line", "plain text discards ASS controls and preserves literal braces")
            player.clearSubtitle()
            check(text == nil, "Off clears embedded text cue publication")
        }
        do {
            let canvas = player.view.subviews.compactMap { $0 as? VortXAetherSubtitleCanvas }.first!
            canvas.frame = CGRect(x: 0, y: 0, width: 1000, height: 1000)
            let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            let image = SubtitleImage(cgImage: context.makeImage()!,
                position: CGRect(x: 0.25, y: 0.75, width: 0.5, height: 0.1),
                canvasSize: CGSize(width: 1920, height: 1080))
            engine.clock.sourceTime = 3
            engine.subtitleCues = [SubtitleCue(id: 901, startTime: 2, endTime: 4, body: .image(image))]
            check(canvas.imageLayers.count == 1 && canvas.imageLayers[0].contents != nil,
                  "active embedded bitmap reaches an actual image layer instead of being discarded")
            let frame = VortXAetherSubtitleCanvas.imageRect(position: image.position, canvas: image.canvasSize,
                video: CGSize(width: 1920, height: 1080), bounds: canvas.bounds, mode: "fit")
            check(abs(frame.minY - 640.625) < 0.001 && abs(frame.width - 500) < 0.001,
                  "bitmap geometry uses top-origin authored position within letterboxed video")
            check(abs(canvas.imageLayers[0].frame.minY - frame.minY) < 0.001
                    && abs(canvas.imageLayers[0].frame.width - frame.width) < 0.001,
                  "actual bitmap layer uses the admitted authored geometry")
            engine.subtitleCues = [SubtitleCue(id: 901, startTime: 2, endTime: 4,
                body: .image(SubtitleImage(cgImage: image.cgImage,
                    position: CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.1))))]
            check(canvas.imageLayers[0].frame != frame, "reused cue id cannot cache an earlier bitmap geometry")
            check(VortXAetherSubtitleCanvas.imageRect(position: CGRect(x: CGFloat.infinity, y: 0, width: 1, height: 1),
                canvas: .zero, video: CGSize(width: 1920, height: 1080), bounds: canvas.bounds, mode: "fit") == .zero,
                  "nonfinite authored geometry is rejected before reaching CoreAnimation")
            let cue = CGRect(x: 0.25, y: 0.75, width: 0.5, height: 0.1)
            let square = CGRect(x: 0, y: 0, width: 1000, height: 1000)
            func geometry(_ coded: CGSize, _ display: CGSize, _ mode: String,
                          authored: CGSize? = nil, measured: CGRect? = nil) -> CGRect {
                VortXAetherSubtitleCanvas.imageRect(position: cue, canvas: authored ?? coded,
                    video: coded, bounds: square, mode: mode, displayVideo: display, measuredVideoRect: measured)
            }
            let hd = CGSize(width: 1920, height: 1080), dvd = CGSize(width: 720, height: 576)
            let dvdDisplay = CGSize(width: 1024, height: 576)
            let stretched = geometry(hd, hd, "stretch")
            check(abs(stretched.minY - 750) < 0.001 && abs(stretched.height - 100) < 0.001,
                  "stretch independently maps authored subtitle Y and height with the stretched video")
            let fill = geometry(hd, hd, "fill")
            check(abs(fill.minY - 750) < 0.001 && abs(fill.height - 100) < 0.001
                    && abs(fill.minX - 55.5555556) < 0.001,
                  "fill follows the centered cropped picture rectangle rather than the fit rectangle")
            let dvdFit = geometry(dvd, dvdDisplay, "fit")
            check(abs(dvdFit.minY - 640.625) < 0.001 && abs(dvdFit.height - 56.25) < 0.001,
                  "anamorphic720x576 displays16x9 while authored subtitle coordinates remain coded-axis")
            let dvdStretch = geometry(dvd, dvdDisplay, "stretch")
            check(abs(dvdStretch.minY - 750) < 0.001 && abs(dvdStretch.height - 100) < 0.001,
                  "anamorphic DVD stretch uses independent display-axis scaling")
            let cropped = geometry(CGSize(width: 1920, height: 800), CGSize(width: 1920, height: 800),
                "fit", authored: hd)
            check(abs(cropped.minY - 640.625) < 0.001 && abs(cropped.height - 56.25) < 0.001,
                  "taller authored subtitle canvas retains captions in cropped-rip letterbox bars")
            let measured = geometry(dvd, hd, "fit", measured: CGRect(x: 40, y: 100, width: 800, height: 450))
            check(abs(measured.minY - 437.5) < 0.001 && abs(measured.height - 45) < 0.001,
                  "native measured picture rectangle outranks reconstructed display aspect")
            engine.sourceVideoWidth = 720; engine.sourceVideoHeight = 576
            engine.sourceVideoPixelAspectRatio = 64.0 / 45.0
            engine.softwareDisplaySize = dvdDisplay
            engine.subtitleCues = [SubtitleCue(id: 903, startTime: 2, endTime: 6,
                body: .image(SubtitleImage(cgImage: image.cgImage, position: cue, canvasSize: dvd)))]
            check(abs(canvas.imageLayers[0].frame.minY - 640.625) < 0.001,
                  "actual wrapper uses authoritative software display size for anamorphic bitmap presentation")
            engine.clock.sourceTime = 6
            check(canvas.imageLayers.isEmpty, "bitmap clears exactly at its exclusive cue end")
            engine.subtitleTracks = [TrackInfo(id: 11, name: "English"), TrackInfo(id: 12, name: "French")]
            engine.activeSubtitleTrackIndex = 11
            player.selectSecondarySubtitleTrack(id: 12)
            check(player.activeSecondarySubtitleTrackID == 12 && engine.isSecondarySubtitleActive,
                  "genuine secondary channel selects independently from the primary")
            player.selectSubtitleTrack(id: 12)
            check(player.activeSecondarySubtitleTrackID == nil && engine.activeSubtitleTrackIndex == 12,
                  "same track cannot remain primary and secondary simultaneously")
            engine.clock.sourceTime = 3
            engine.subtitleCues = [SubtitleCue(id: 902, startTime: 2, endTime: 6, body: .image(image))]
            check(canvas.imageLayers.count == 1, "bitmap is active immediately before explicit Off")
            player.clearSubtitle()
            check(canvas.imageLayers.isEmpty, "Off clears native bitmap presentation immediately")
        }
        do {
            // A skip or chapter jump asks AetherEngine for an exact landing; a scrub keeps its keyframe seek.
            let before = engine.seekRequests.count
            await player.seek(to: 92.5, exact: true)
            await player.seek(to: 40, exact: false)
            let issued = engine.seekRequests.dropFirst(before)
            check(issued.map(\.seconds) == [92.5, 40] && issued.map(\.exact) == [true, false],
                  "the actual wrapper hands the exact flag to AetherEngine's seek(to:exact:)")
        }
        player.stop()
        check(!player.positionIsSettled, "stop immediately retires stored settlement snapshot")
        print("\(checks) actual wrapper observation checks passed")
    }
}

private final class DualLayerChoice: UserDefaults {
    override func string(forKey key: String) -> String? { "DualLayerDolbyVision" }
    override func object(forKey key: String) -> Any? { nil }
}

@MainActor private final class DualLayerPermit {
    var current = true
}

@MainActor private final class DualLayerFixture {
    let player: VortXAetherPlayer
    let permit = DualLayerPermit()
    let engine: AetherEngine
    var failures = [String]()
    var ends = 0
    init() throws {
        player = try VortXAetherPlayer(preferences: DualLayerChoice())
        player.detectAudioLayout = { nil }
        engine = AetherEngine.latest
        player.onState = { [weak self] in
            if case .ended = $0 { self?.ends += 1 }
            if case .failed(let reason) = $0 { self?.failures.append(reason) }
        }
    }
    func mount(dual: Bool = true, live: Bool = false) async throws {
        AetherEngine.builtFeatures = dual ? ["DualLayerDolbyVision", "DolbyVisionFelCurves"] : ["DolbyVisionFelCurves"]
        let grant = permit
        try await player.load(url: URL(fileURLWithPath: "/synthetic-never-opened.mkv"),
                              headers: ["X-Test": "sample"], live: live, startPosition: 131.125,
                              audioDelaySeconds: 0.175, preferredAudioLanguages: ["en", "de"],
                              admission: { grant.current })
        engine.isBuffering = false
        engine.sourceDVProfile = 7
        engine.videoRoute = "software"
        engine.hasFirstFrameReadyForDisplay = true
        player.play()
        await roll()
    }
    func roll() async {
        for _ in 0..<2 {
            engine.clock.currentTime += 0.125
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
    func begin() { engine.isBuffering = true }
    func end() { engine.isBuffering = false }
    func held() async {
        begin()
        try? await Task.sleep(for: .milliseconds(1060))
        end()
        await roll()
    }
    func prove(_ count: String = "24") {
        EngineLog.structuredHandler?("[DualLayerVideoDecoder] totals: composed=\(count), bypassDeadline=1, bypassHeldWall=0, bypassBackstop=3", .swPlayback, .info)
    }
}

@MainActor private enum DualLayerCase {
    static func check(_ ok: Bool, _ name: String) {
        AetherPlayerObservationTests.check(ok, name)
    }
    static func pure() {
        func move(_ s: inout VortXAetherDualStops) { s.observe(position: 10); s.observe(position: 10.1) }
        var s = VortXAetherDualStops()
        check(!s.start(at: 0) && !s.finish(at: 5), "startup does not count")
        s.observe(position: .nan); s.observe(position: .infinity); s.observe(position: -1)
        s.observe(position: 25); s.observe(position: 25)
        check(!s.start(at: 6) && !s.finish(at: 9), "invalid and stationary clocks cannot arm")
        move(&s)
        check(!s.start(at: 10) && !s.finish(at: 11), "strictly over one second")
        move(&s)
        check(!s.start(at: 12) && !s.finish(at: 13.0001), "one real hold alone never corrects")
        check(!s.start(at: 14) && !s.finish(at: 18), "chatter without forward motion ignored")
        move(&s)
        check(s.start(at: 19) && !s.finish(at: 19.9999999), "a short second hold never corrects")
        move(&s)
        check(s.start(at: 29), "begins a second hold after progress")
        s.interrupt()
        check(!s.finish(at: 32), "pause and seek cancel the partial hold")
        move(&s)
        check(s.start(at: 72) && s.finish(at: 73.02), "two genuine holds with onsets exactly 60 s apart")
        check(!s.finish(at: 80), "falling edge and timer cannot both claim")
        move(&s)
        check(!s.start(at: 132.001) && !s.finish(at: 134), "a hold outside 60s becomes the first of a new pair")
        move(&s)
        check(s.start(at: 150) && s.finish(at: 152), "rolling 60s window")
    }

    // SDK 7.85 sends the same kind for a failed primary open. Match its final
    // compositor diagnosis only, from a session that really presented frames.
    private static let fatal = "Playback error: Dolby Vision FEL composition stalled: the GPU stopped completing frames and did not recover"

    private static func composerFailures() async throws {
        func fire(_ f: DualLayerFixture, _ message: String = fatal,
                  _ kind: AetherEngine.PlaybackErrorInfo.Kind = .softwarePipelineFailed) {
            f.engine.errorInfo = .init(kind: kind)
            f.engine.state = .error(message)
        }
        func prepared() async throws -> DualLayerFixture {
            let f = try DualLayerFixture()
            try await f.mount()
            f.engine.duration = 3600
            f.prove("83"); f.prove("83") // Positive work before a run of bypasses.
            return f
        }
        func settle(_ ms: Int = 25) async throws { try await Task.sleep(for: .milliseconds(ms)) }

        do {
            let f = try DualLayerFixture()
            try await f.player.load(url: URL(fileURLWithPath: "/synthetic-never-opened.mkv"),
                                    headers: nil, live: false, startPosition: 35)
            f.engine.sourceDVProfile = 7
            f.engine.videoRoute = "software"
            f.engine.duration = 3600
            f.prove()
            fire(f)
            check(f.failures == [fatal] && f.engine.correctionAttempts == 0 && f.engine.playRequests.isEmpty,
                  "cold composer failure goes straight to existing fallback")
            f.player.stop()
        }
        for condition in ["primary", "credentials", "other text", "paused", "seek", "head", "tail", "invalid clock",
                          "native", "no frame", "not ready", "no composition", "profile"] {
            let f = try await prepared(), e = f.engine
            var message = fatal
            switch condition {
            case "primary": message = "Playback error: Decoder session failed"
            case "other text": message += " "
            case "paused": f.player.pause()
            case "seek": e.isSeeking = true
            case "head": e.clock.currentTime = 1
            case "tail": e.clock.currentTime = e.duration - 0.5
            case "invalid clock": e.clock.currentTime = .nan
            case "native": e.videoRoute = "loopback"
            case "no frame": e.hasFirstFrameReadyForDisplay = false
            case "not ready": e.isSessionReady = false
            case "no composition": f.prove("0")
            case "profile": e.sourceDVProfile = 5
            default: break
            }
            fire(f, message, condition == "credentials" ? .sourceRefused : .softwarePipelineFailed)
            check(f.failures == [message] && f.ends == 0 && e.correctionAttempts == 0 && e.playRequests == [.loading],
                  "no composer correction for \(condition)")
            f.player.stop()
        }
        do {
            let f = try await prepared(), e = f.engine, clock = e.currentTime
            e.simulateDualDisk(budget: nil)
            f.player.setAudioDelay(-0.325)
            e.activeAudioTrackIndex = 6
            e.activeSubtitleTrackIndex = 9
            fire(f)
            check(f.failures.isEmpty && e.correctionAttempts == 0 && e.state == .error(fatal),
                  "never reload from inside the old state setter")
            try await settle()
            check(e.correctionAttempts == 1 && e.restoredAutoplay == [false] && e.playRequests == [.loading, .paused] &&
                  e.state == .playing && f.failures.isEmpty && f.ends == 0,
                  "one authorized Play after the replacement becomes ready")
            check(e.lastOptions.forwardBufferSegments == 2700 && e.lastOptions.sessionCacheByteBudget == 4_000_000_000,
                  "curves fallback bounds the expanded disk window")
            check(e.currentTime == clock && e.lastOptions.foldsDolbyVisionFEL && !e.lastOptions.preferDualLayerDolbyVision &&
                  e.activeAudioTrackIndex == 6 && e.activeSubtitleTrackIndex == 9 && e.audioDelaySeconds == -0.325,
                  "preserve settled time, both track picks and signed delay")
            fire(f)
            try await settle()
            check(e.correctionAttempts == 1 && f.failures == [fatal], "a second fatal cannot demote again")
            f.player.stop()
        }
        do {
            let f = try await prepared(), e = f.engine
            e.simulateDualDisk(budget: 100_000_000)
            fire(f)
            try await settle()
            check(e.lastOptions.forwardBufferSegments == 2700 && e.lastOptions.sessionCacheByteBudget == 100_000_000,
                  "curves fallback preserves the low-space limit")
            f.player.stop()
        }
        for change in ["pause", "seek", "clock", "revoked", "stop", "replace", "new error", "old EOF"] {
            let f = try await prepared(), e = f.engine
            fire(f)
            switch change {
            case "pause": f.player.pause()
            case "seek": await f.player.seek(to: 55, exact: true)
            case "clock": e.clock.currentTime += 1
            case "revoked": f.permit.current = false
            case "stop": f.player.stop()
            case "replace": try await f.mount()
            case "new error": e.state = .error("source failed")
            case "old EOF": e.state = .ended
            default: break
            }
            try await settle()
            let expected = ["stop", "revoked", "replace"].contains(change) ? [] : (change == "new error" ? ["source failed"] : [fatal])
            check(e.correctionAttempts == 0 && f.failures == expected && f.ends == 0 && !e.playRequests.contains(.error(fatal)),
                  "between fatal and reload, \(change) takes precedence")
            f.player.stop()
        }
        for change in ["refusal", "no rebuild", "pause", "new play", "stop", "revoked", "error", "same fatal",
                       "old EOF", "new seek", "late ready"] {
            let f = try await prepared(), e = f.engine, clock = e.currentTime
            if change == "refusal" { e.correctionBehavior = .refuse }
            if change == "no rebuild" { e.correctionBehavior = .ignore }
            e.duringRestore = {
                switch change {
                case "pause": f.player.pause()
                case "new play": f.player.pause(); f.player.play()
                case "stop": f.player.stop()
                case "revoked": f.permit.current = false
                case "error": e.state = .error("replacement failed")
                case "same fatal": fire(f)
                case "old EOF": e.state = .ended
                case "new seek": e.send(.init(id: 13, origin: .programmatic, outcome: .began, target: 200))
                case "late ready": e.isSessionReady = false; e.clock.currentTime = 0
                default: break
                }
            }
            fire(f)
            try await settle()
            if change == "late ready" {
                check(e.playRequests == [.loading] && f.failures.isEmpty, "wait for replacement readiness")
                e.isSessionReady = true
                try await settle(100)
                check(e.playRequests == [.loading] && f.failures.isEmpty, "never restart from zero on readiness alone")
                e.clock.currentTime = clock
                try await settle(100)
            }
            let expected = ["refusal", "no rebuild", "same fatal", "old EOF"].contains(change) ? [fatal] :
                (change == "error" ? ["replacement failed"] : [])
            let plays: [PlaybackState] = ["new play", "late ready"].contains(change) ? [.loading, .paused] : [.loading]
            check(e.correctionAttempts == 1 && e.playRequests == plays && f.failures == expected && f.ends == 0,
                  "during fatal correction, \(change) gives one owned outcome")
            e.duringRestore = nil
            f.player.stop()
        }
    }

    static func run() async throws {
        let lines = OSAllocatedUnfairLock(initialState: [String]())
        VortXAetherLogRegistration.install { value in lines.withLock { $0.append(value) } }
        func receipt() -> [String] { lines.withLock { $0 } }
        pure()
        let item = try DualLayerFixture()
        let engine = item.engine
        try await item.mount()
        check(engine.lastOptions.preferDualLayerDolbyVision && !engine.lastOptions.foldsDolbyVisionFEL,
              "eligible dual request actually mounted")
        item.prove("3"); item.prove("3"); item.prove("0"); item.prove("-1"); item.prove("3.5"); item.prove(String(repeating: "9", count: 220))
        VortXAetherPlayer.observeDualComposition("[DualLayerVideoDecoder] summary: composed=234, bypassDeadline=0")
        await item.held()
        item.prove()
        await item.held()
        check(engine.restoredAutoplay.isEmpty, "neither a setting nor malformed or bypass-only totals prove composition")
        item.begin()
        try await Task.sleep(for: .milliseconds(30))
        item.player.pause()
        try await Task.sleep(for: .milliseconds(1030))
        item.end()
        check(engine.restoredAutoplay.isEmpty, "manual pause cancels an armed timer")
        item.player.play()
        await item.roll()
        item.begin()
        await item.player.seek(to: 133.25, exact: true)
        try await Task.sleep(for: .milliseconds(1040))
        item.end()
        check(engine.restoredAutoplay.isEmpty, "manual seek cancels an armed timer")
        await item.roll()
        item.player.setAudioDelay(-0.35)
        engine.activeAudioTrackIndex = 4
        engine.activeSubtitleTrackIndex = nil
        let settled = engine.currentTime
        item.begin()
        try await Task.sleep(for: .milliseconds(1200))
        check(engine.restoredAutoplay == [true] && engine.state == .playing, "second sustained stop corrects before the falling edge")
        check(!engine.lastOptions.preferDualLayerDolbyVision && engine.lastOptions.foldsDolbyVisionFEL, "correction selects only curves")
        check(engine.lastOptions.forwardBufferSegments == nil, "correction leaves the automatic cache window alone")
        check(engine.currentTime == settled && engine.activeAudioTrackIndex == 4 && engine.activeSubtitleTrackIndex == nil &&
              engine.audioDelaySeconds == -0.35 && engine.lastOptions.preferredAudioLanguages == ["en", "de"] &&
              engine.lastOptions.httpHeaders == ["X-Test":"sample"], "Kit keeps the mounted engine, exact clock, audio, delay, Off and options")
        check(receipt() == ["dual two stops, requesting curves","dual curves reload complete"],
              "one safe start and finish receipt")
        item.end()
        item.prove()
        await item.roll()
        await item.held()
        await item.held()
        check(engine.restoredAutoplay.count == 1, "one correction per mount including repeated stops on the rebuilt session")
        item.player.stop()

        let first = try DualLayerFixture()
        try await first.mount()
        let other = try DualLayerFixture()
        try await other.mount()
        first.prove()
        other.player.stop()
        await first.held()
        first.prove()
        await first.held()
        check(first.engine.restoredAutoplay.isEmpty, "an overlapping owner's total was never attributed")
        first.begin()
        first.permit.current = false
        try await Task.sleep(for: .milliseconds(1200))
        check(first.engine.restoredAutoplay.isEmpty, "revoked admission cannot reload")
        first.end()
        first.player.stop()

        let replacement = try DualLayerFixture()
        try await replacement.mount()
        replacement.prove()
        await replacement.held()
        replacement.begin()
        replacement.player.stop()
        try await replacement.mount()
        replacement.prove()
        await replacement.held()
        check(replacement.engine.restoredAutoplay.isEmpty, "a replacement load inherits no pending timer or previous count")
        replacement.engine.duringRestore = { replacement.player.stop() }
        let logBefore = receipt().count
        replacement.begin()
        try await Task.sleep(for: .milliseconds(1070))
        check(replacement.engine.restoredAutoplay.count == 1 && replacement.engine.state == .idle &&
              replacement.failures.isEmpty && receipt().count == logBefore + 1,
              "stop during reload cannot resume or report completion on a retired player")
        replacement.engine.duringRestore = nil

        let fallback = try DualLayerFixture()
        try await fallback.mount()
        fallback.prove()
        await fallback.held()
        fallback.engine.duringRestore = { fallback.engine.state = .error("synthetic failure") }
        fallback.begin()
        try await Task.sleep(for: .milliseconds(1200))
        check(fallback.failures == ["synthetic failure"] && fallback.engine.restoredAutoplay.count == 1,
              "a published fatal error plus a thrown reload is reported once")
        fallback.engine.duringRestore = nil
        fallback.player.stop()

        let boundary = receipt().count
        try await composerFailures()
        let corrections = receipt().dropFirst(boundary)
        check(corrections.contains("dual fatal curves reload ready") &&
              corrections.allSatisfy { !$0.contains("://") && !$0.contains(fatal) },
              "composer correction records bounded status only")
    }
}
