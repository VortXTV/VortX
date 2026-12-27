import AVFoundation
import Foundation

// The two playbackStats() implementations are compiled verbatim by test-apple-playback-info.sh.
@MainActor final class MPVFixture {
    var mpv: Int? = 1, activeLoadToken: Int? = 1
    var nativeMediaAdmission: (() -> Bool)?
    var strings: [String: String] = [:], ints: [String: Int] = [:], numbers: [String: Double] = [:]
    var appliedDynamicRange: ContentDynamicRange?
    var requestedHardwareDecoder = "videotoolbox"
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

@MainActor final class AppleFixture {
    let player = AVPlayer()
    var item: AVPlayerItem? { player.currentItem }
    var activeLoadToken: Int? = 1
    var nativeMediaAdmission: (() -> Bool)?
    var audioGroup: AVMediaSelectionGroup?, badgeMetadataSelection: AVMediaSelectionOption?
    var badgeMetadataItem: AVPlayerItem?
    var infoFormat = AVPlaybackInfo.Format()
    var isRemuxMounted = false
    var selectedRemuxAudioSourceIndex: Int?
    struct AudioTrack {
        enum Delivery { case transcode, streamCopy }
        let sourceIndex: Int, codec: String, channels: Int, delivery: Delivery?
        let outputCodec: String?, activeChannels: Int?
    }
    var remuxSourceAudioTracks: [AudioTrack] = []
    struct Signaling { let fps: Double, videoCodec: String }
    struct Server { var signaling: Signaling? }
    struct Remote { let authoritativeFrameRate: Double }
    var remuxHLSServer: Server?, remuxRemoteMount: Remote?
}

@main @MainActor enum PlaybackInfoTests {
    static func main() throws {
        var failures = 0
        func check(_ condition: Bool, _ label: String) {
            if !condition { failures += 1 }
            print(condition ? "PASS" : "FAIL", label)
        }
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
        let item = AVPlayerItem(asset: AVMutableComposition())
        apple.player.replaceCurrentItem(with: item)
        apple.badgeMetadataItem = item
        apple.infoFormat = .init(videoCodec: "hvc1", frameRate: 24, range: .pq,
                                 audioCodec: "aac", channels: 2, sampleRate: 44100)
        func native() -> [String: String] { Dictionary(uniqueKeysWithValues: apple.playbackStats()) }
        check(native()["Player"] == "AVPlayer" && native()["Video codec"] == "HEVC"
              && native()["Audio format"] == "2ch · 44.1 kHz" && native()["Input range"] == "HDR (PQ)",
              "AVPlayer without access logs still exposes enabled formats")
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
        if failures != 0 { exit(1) }
    }
}
