import AVFoundation
import Foundation

// The two playbackStats() implementations are compiled verbatim by test-apple-playback-info.sh.
@MainActor final class MPVFixture {
    var mpv: Int? = 1, activeLoadToken: Int? = 1
    var nativeMediaAdmission: (() -> Bool)?
    var strings: [String: String] = [:], ints: [String: Int] = [:], numbers: [String: Double] = [:]
    var appliedDynamicRange: ContentDynamicRange?
    var requestedHardwareDecoder = "videotoolbox"
    struct Output { var drawableGeneration: UInt64 = 20 }
    var metalLayer = Output()
    var settled = true
    struct Transport {
        var seekSettled: Bool, seekGeneration: UInt64 = 3
        var position: Double? = 8, playbackRequested = true, cachedAhead: Double? = 3.25
    }
    func localNNTPPlaybackSample(owner: Int) -> Transport? { Transport(seekSettled: settled) }
    #if os(tvOS)
    var lastReceiptFrameDropsPerMinute: Double?
    #endif
    func callbackLoadToken(requiresLoadedFile: Bool) -> Int? { activeLoadToken }
    func getInt(_ key: String) -> Int { ints[key] ?? 0 }
    func getString(_ key: String) -> String? { strings[key] }
    func diagnosticInt(_ key: String) -> Int? { ints[key] }
    func diagnosticDouble(_ key: String) -> Double? { numbers[key] ?? ints[key].map(Double.init) }
}

enum MPVProperty { static let aid = "aid" }

struct MPVDemuxerCacheSnapshot {
    static func read(from handle: Int, includeMeterData: Bool) -> Self { .init() }
    var meterRanges: [(Double, Double)] { [(4, 9), (20, 30)] }
    func integer(_ key: String) -> Int? { key == "raw-input-rate" ? 625_000 : nil }
}

@MainActor final class AppleFixture {
    let player = AVPlayer()
    var item: AVPlayerItem? { player.currentItem }
    var activeLoadToken: Int? = 1
    var nativeMediaAdmission: (() -> Bool)?
    var audioGroup: AVMediaSelectionGroup?, badgeMetadataSelection: AVMediaSelectionOption?
    var badgeMetadataItem: AVPlayerItem?
    var infoFormat = AVPlaybackInfo.Format()
    var isRemuxMounted = false
    var seekRequestGeneration: UInt64 = 1
    var remuxTimelineOrigin = 0.0
    var pendingRequestedSourcePositionSeconds: Double?
    var playbackRequested = true
    var meterPositionSettled = true
    var selectedRemuxAudioSourceIndex: Int?
    struct AudioTrack {
        enum Delivery { case transcode, streamCopy }
        let sourceIndex: Int, codec: String, channels: Int, delivery: Delivery?
        let outputCodec: String?, activeChannels: Int?
    }
    var remuxSourceAudioTracks: [AudioTrack] = []
    var usingHDRFallbackItem = false
    var infoNativeProfile: Int?
    struct Signaling {
        var fps: Double = 24, videoCodec = "hvc1"
        var dolbyVision = false, videoRange: String?
        var sourceContainer: String?, sourceDolbyVisionProfile: Int?, sourceTransfer: String?
    }
    struct Server { var signaling: Signaling? }
    struct Remote { var authoritativeFrameRate: Double = 24, carriesDolbyVision = false, videoRange: String? }
    var remuxHLSServer: Server?, remuxRemoteMount: Remote?
}

private final class MeterSplitItem: AVPlayerItem, @unchecked Sendable {
    override func currentTime() -> CMTime { CMTime(value: 10, timescale: 1) }
    override var loadedTimeRanges: [NSValue] {
        [(8, 13), (13, 19), (21, 90)].map { start, end in
            NSValue(timeRange: CMTimeRange(start: CMTime(value: Int64(start), timescale: 1),
                                          end: CMTime(value: Int64(end), timescale: 1)))
        }
    }
}

@main @MainActor enum PlaybackInfoTests {
    static func main() throws {
        var failures = 0
        func check(_ condition: Bool, _ label: String) {
            if !condition { failures += 1 }
            print(condition ? "PASS" : "FAIL", label)
        }
        let samples = PlaybackPictureProbe()
        check(!samples.take(at: 0, ready: false), "a missing picture does not consume the sample")
        var readyChecks = 0
        func pictureReady() -> Bool { readyChecks += 1; return true }
        let times = (0...70).filter { samples.take(at: UInt64($0) * 1_000_000_000, ready: pictureReady()) }
        check(readyChecks == 5, "display sampling avoids polling player state between readings")
        check(times == [0, 2, 6, 15, 60] && samples.finished, "display snapshots retire after five readings")
        check(samples.changed("A") && !samples.changed("A") && samples.changed("B"),
              "unchanged display snapshots stay quiet")
        check(PlaybackPictureProbe.fields(metadata: false, current: 1.42, potential: 2.0)
            == "per_frame_hdr=false edr=1.42 potential_edr=2.00", "display headroom is separate from the item's metadata flag")
        check(PlaybackPictureProbe.fields(metadata: nil, current: .nan, potential: .infinity)
            == "per_frame_hdr=unknown edr=unknown potential_edr=unknown", "missing or invalid display readings stay unknown")
        // Use an isolated suite without asking a display to switch modes.
        let key = FrameRateFixture.matchFrameRateKey
        let defaults = FrameRateFixture.UserDefaults.standard
        defer { defaults.removePersistentDomain(forName: FrameRateFixture.suite) }
        check(FrameRateFixture.enabled, "match frame rate on by default")
        defaults.set(false, forKey: key)
        check(!FrameRateFixture.enabled, "match frame rate preserves explicit off")
        defaults.set(true, forKey: key)
        check(FrameRateFixture.enabled, "match frame rate reads the next choice")

        let mpv = MPVFixture()
        func read() -> [String: String] { Dictionary(uniqueKeysWithValues: mpv.playbackStats()) }
        mpv.strings = ["video-format": "hevc", "file-format": "matroska,webm",
                       "audio-codec-name": "eac3", "audio-params/channels": "5.1(side)",
                       "audio-params/format": "s16", "audio-out-params/format": "floatp", "audio-spdif": "eac3",
                       "video-params/gamma": "pq", "current-ao": "coreaudio"]
        mpv.ints = ["aid": 1, "video-params/w": 3840, "video-params/h": 1608,
                    "audio-params/channel-count": 6, "audio-params/samplerate": 44100,
                    "audio-out-params/channel-count": 2, "audio-out-params/samplerate": 48000]
        mpv.numbers = ["container-fps": 23.976, "video-bitrate": 20_125_000, "demuxer-cache-duration": 3.25]
        let source = read()
        check(source["Container"] == "Matroska / WebM" && source["Video codec"] == "HEVC"
              && source["Resolution"] == "3840×1608" && source["Frame rate"] == "23.976 fps",
              "container, active video and fractional frame rate")
        check(source["Audio codec"] == "EAC3" && source["Audio format"] == "6ch · 5.1(side) · 44.1 kHz"
              && source["Audio output"] == "PCM · 2ch · 48 kHz" && source["Passthrough"] == nil,
              "output format overrides the passthrough preference, preserving 44.1 kHz input")
        check(source["Video decoder"] == nil && source["Dropped"] == nil,
              "missing decoder and counters are not software or zero")
        mpv.strings["hwdec-current"] = "videotoolbox-copy"
        mpv.ints["frame-drop-count"] = 0
        check(read()["Video decoder"]?.contains("Hardware") == true && read()["Dropped"] == "0 total",
              "confirmed hardware decode and measured zero")
        var measured: PlaybackMeterInput?
        _ = mpv.playbackStats(readMeter: { measured = $0 })
        check(measured?.cached == 4...9 && measured?.ahead == 3.25 && measured?.inputBytesPerSecond == 625_000 &&
              measured?.outputCount == 20 && measured?.dropped == 0 && measured?.revision == 3,
              "mounted demuxer reads only measured rates, counters and the cache range at playhead")
        mpv.settled = false
        measured = nil
        _ = mpv.playbackStats(readMeter: { measured = $0 })
        check(measured == nil, "unsettled seeks cannot contribute a previous cache sample")
        mpv.settled = true
        mpv.strings["hwdec-current"] = "no"
        check(read()["Video decoder"]?.contains("software") == true, "verified silent fallback")
        mpv.strings["audio-codec-name"] = "truehd"
        for key in ["audio-params", "audio-out-params"] {
            mpv.strings["\(key)/format"] = "spdif-truehd"
            mpv.strings["\(key)/channels"] = "stereo"
            mpv.ints["\(key)/channel-count"] = 2
            mpv.ints["\(key)/samplerate"] = 192000
        }
        let carrier = read()
        check(carrier["Audio codec"] == "TrueHD" && carrier["Audio format"] == nil
              && carrier["Audio output"] == "IEC 61937" && carrier["Passthrough"] == nil,
              "encoded carriers are not decoded speaker counts, sample rates or proof of passthrough")
        mpv.strings["audio-params/format"] = nil
        mpv.strings["audio-out-params/format"] = "unknown"
        check(read()["Audio format"] == nil && read()["Audio output"] == nil,
              "unknown sample encoding cannot imply PCM")
        mpv.ints["aid"] = nil
        check(read()["Audio codec"] == nil && read()["Audio output"] == nil,
              "deselected audio clears input and output together")
        mpv.strings["video-format"] = "https://example.invalid/private"
        mpv.strings["file-format"] = "/Users/private"
        mpv.strings["video-params/primaries"] = "viewer@example.invalid"
        mpv.numbers["container-fps"] = .infinity
        check(!read().values.joined().contains("private") && !read().values.joined().contains("@")
              && read()["Frame rate"] == nil, "no URLs, raw paths, account identifiers or nonfinite numbers")
        mpv.activeLoadToken = nil
        check(read().isEmpty, "retired mpv load has no rows")
        let apple = AppleFixture()
        let item = MeterSplitItem(asset: AVMutableComposition())
        apple.player.replaceCurrentItem(with: item)
        apple.badgeMetadataItem = item
        apple.infoFormat = .init(videoCodec: "hvc1", frameRate: 24, range: .pq,
                                 audioCodec: "aac", channels: 2, sampleRate: 44100)
        func native() -> [String: String] { Dictionary(uniqueKeysWithValues: apple.playbackStats()) }
        check(native()["Player"] == "AVPlayer" && native()["Video codec"] == "HEVC"
              && native()["Audio format"] == "2ch · 44.1 kHz" && native()["Input range"] == "HDR (PQ)",
              "AVPlayer without access logs still exposes enabled formats")
        measured = nil
        _ = apple.playbackStats(readMeter: { measured = $0 })
        check(measured?.path == .direct && measured?.bytes == nil && measured?.dropped == nil,
              "AVPlayer with no events does not manufacture network or drop readings")
        apple.isRemuxMounted = true
        apple.remuxTimelineOrigin = 40
        _ = apple.playbackStats(readMeter: { measured = $0 })
        check(measured?.cached == 48...59 && measured?.ahead == 9,
              "native remux bounds follow the achieved source origin without counting a future island")
        apple.remuxHLSServer = .init(signaling: .init(dolbyVision: true, videoRange: "PQ",
            sourceContainer: "matroska,webm", sourceDolbyVisionProfile: 7, sourceTransfer: "PQ"))
        var picture = native()
        check(picture["Input range"] == "Dolby Vision" && picture["Dolby Vision profile"] == "7"
              && picture["Renderer range"] == "HDR (PQ)" && picture["Container"] == "Matroska / WebM"
              && picture["Video path"] == "AVPlayer · HLS remux",
              "Profile 7 source stays separate from a base-layer observation and remux transport")
        apple.infoFormat.range = .dolbyVision
        check(native()["Renderer range"] == "Dolby Vision", "observed DV renderer keeps its own range")
        apple.usingHDRFallbackItem = true
        picture = native()
        check(picture["Input range"] == "Dolby Vision" && picture["Dolby Vision profile"] == "7"
              && picture["Renderer range"] == "HDR (PQ)", "HDR fallback does not rewrite the file")
        apple.remuxHLSServer?.signaling?.videoRange = "HLG"
        apple.remuxHLSServer?.signaling?.sourceDolbyVisionProfile = 8
        check(native()["Renderer range"] == "HLG" && native()["Dolby Vision profile"] == "8",
              "HLG fallback keeps the source profile")
        apple.remuxHLSServer = nil
        apple.remuxRemoteMount = .init(carriesDolbyVision: true, videoRange: "PQ")
        picture = native()
        check(picture["Input range"] == "Dolby Vision" && picture["Renderer range"] == "HDR (PQ)"
              && picture["Dolby Vision profile"] == nil && picture["Container"] == nil,
              "a hosted mount never invents missing container and profile facts")
        apple.remuxRemoteMount?.videoRange = nil
        check(native()["Renderer range"] == "HDR (PQ)", "a missing fallback range matches the master’s PQ default")
        apple.remuxRemoteMount?.videoRange = "dolbyVision"
        check(native()["Renderer range"] == "HDR (PQ)", "a malformed fallback hint cannot restore a DV label")
        apple.remuxRemoteMount = nil
        apple.usingHDRFallbackItem = false
        apple.infoFormat.range = .unknown
        for (tag, label) in [("PQ", "HDR (PQ)"), ("HLG", "HLG"), ("SDR", "SDR")] {
            apple.remuxHLSServer = .init(signaling: .init(sourceContainer: "mov,mp4,m4a,3gp,3g2,mj2",
                sourceTransfer: tag))
            picture = native()
            check(picture["Input range"] == label && picture["Renderer range"] == label
                  && picture["Container"] == "QuickTime / MP4" && picture["Dolby Vision profile"] == nil,
                  "plain remux retains its proven " + tag + " without a playlist range")
        }
        apple.remuxHLSServer = .init(signaling: .init(sourceContainer: "/private/title.mkv",
            sourceDolbyVisionProfile: Int.max, sourceTransfer: "private"))
        picture = native()
        check(picture["Container"] == nil && picture["Input range"] == nil &&
              picture["Renderer range"] == nil && picture["Dolby Vision profile"] == nil,
              "malformed remux facts never become a display label")
        apple.remuxHLSServer = nil
        apple.isRemuxMounted = false
        apple.remuxTimelineOrigin = 0
        apple.infoFormat.range = .dolbyVision
        apple.infoNativeProfile = 8
        check(native()["Dolby Vision profile"] == "8" && native()["Video path"] == nil,
              "direct native DV uses its own profile without an HLS label")
        apple.infoFormat.range = .pq
        check(native()["Dolby Vision profile"] == nil, "a retired native profile cannot label an ordinary item")
        let revoked = apple.playbackStats(readMeter: { _ in apple.nativeMediaAdmission = { false } })
        check(revoked.isEmpty, "revocation before publication retires the sample")
        apple.nativeMediaAdmission = nil
        apple.pendingRequestedSourcePositionSeconds = 2
        measured = nil
        _ = apple.playbackStats(readMeter: { measured = $0 })
        check(measured == nil, "a pending AVPlayer seek retires the playback history")
        apple.pendingRequestedSourcePositionSeconds = nil
        apple.player.replaceCurrentItem(with: AVPlayerItem(asset: AVMutableComposition()))
        check(native()["Video codec"] == nil && native()["Audio format"] == nil,
              "item replacement drops the previous format sample")
        apple.selectedRemuxAudioSourceIndex = 2
        apple.remuxSourceAudioTracks = [.init(sourceIndex: 2, codec: "truehd", channels: 8,
            delivery: .transcode, outputCodec: "aac", activeChannels: 2)]
        check(native()["Source audio"] == "TrueHD · 8ch" && native()["Audio codec"] == "AAC"
              && native()["Audio format"] == "2ch" && native()["Delivery"] == "Transcoded for AVPlayer",
              "remux source audio stays separate from the stream AVPlayer receives")
        apple.remuxSourceAudioTracks = [.init(sourceIndex: 2, codec: "truehd", channels: 8,
            delivery: .transcode, outputCodec: nil, activeChannels: nil)]
        check(native()["Audio codec"] == nil && native()["Audio format"] == nil,
              "an older host cannot supply missing transcode output from source fields")
        apple.nativeMediaAdmission = { false }
        check(native().isEmpty, "revoked route suppresses playback details")
        check(AVPlaybackInfo.bufferAhead(at: 8, ranges: [(0, 10), (20, 500)]) == 2
              && AVPlaybackInfo.bufferAhead(at: 12, ranges: [(0, 10), (20, 500)]) == nil,
              "a post-seek island cannot inflate the buffer")
        check(AVPlaybackInfo.sum([3, 4]) == 7 && AVPlaybackInfo.sum([]) == nil
              && AVPlaybackInfo.sum([-1]) == nil && AVPlaybackInfo.sum([Int.max, 1]) == nil,
              "access events sum only observed, representable counters")
        check(AVPlaybackInfo.common(["hvc1", "avc1"]) == nil && AVPlaybackInfo.common([48000, 0]) == nil,
              "mixed format descriptions do not imply an active codec or rate")
        let panel = PlaybackInfo.sections([("Player", "AVPlayer"), ("Input range", "Unknown"),
            ("Display HDR output", "Unknown"), ("Buffer", "2.0 s ahead"), ("Dropped", "1 total")])
        check(panel.flatMap(\.rows).map(\.id) == ["Player", "Buffer", "Dropped"],
              "unknown rows are omitted and grouped identifiers remain stable")
        let touch = try String(contentsOfFile: "app/Sources/PlayerScreen.swift", encoding: .utf8)
        let tv = try String(contentsOfFile: "app/SourcesTV/TVPlayerView.swift", encoding: .utf8)
        for screen in [touch, tv] {
            check(screen.contains("PlaybackInfoReadout(") && screen.contains("UsenetMediaGapRow { selectedMissingParts }")
                  && !screen.contains(".playbackStats()"), "live readout replaces static snapshots and preserves missing-parts checks")
        }
        check(tv.contains("if showStats, type == .menu") && tv.contains("playbackInfoAccessibilityItems"),
              "TV Back dismisses playback info and remote accessibility includes live rows")
        for path in ["app/SourcesiOS/DownloadQueueView.swift", "app/SourcesiOS/iOSRootView.swift",
                     "app/SourcesTV/TVDownloadsView.swift"] {
            let screen = try String(contentsOfFile: path, encoding: .utf8)
            check(screen.contains("DownloadRateLabel(record: record)"), "actual transfer rows show byte rates in " + path)
        }
        let server = try String(contentsOfFile: "app/SourcesShared/ServerOriginalControls.swift", encoding: .utf8)
        check(server.components(separatedBy: "DownloadRateLabel(transfer: active.id, bytes: store.received)").count == 3,
              "both owner-filtered server transfers show byte rates")
        if failures != 0 { exit(1) }
    }
}
