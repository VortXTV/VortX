import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#if os(tvOS) && !targetEnvironment(simulator)
import AVKit
#endif
#endif

/// Compare the mounted AVPlayerItem and its own screen across Apple renderers.
/// Headroom describes the OS rendering budget. Panel brightness still requires hardware verification.
/// Reuse clock callbacks for five readings while the display settles, then retire.
@MainActor final class PlaybackPictureProbe {
    private var due: UInt64 = 0
    private var index = 0
    private var last: String?
    private static let delays: [UInt64] = [2, 4, 9, 45]
    var finished: Bool { index > Self.delays.count }

    func take(at now: UInt64, ready: @autoclosure () -> Bool) -> Bool {
        guard !finished, now >= due, ready() else { return false }
        if index < Self.delays.count { due = now &+ Self.delays[index] * 1_000_000_000 }
        index += 1
        return true
    }

    func changed(_ fields: String) -> Bool {
        guard last != fields else { return false }
        last = fields
        return true
    }

    static func fields(metadata: Bool?, current: CGFloat?, potential: CGFloat?) -> String {
        func headroom(_ value: CGFloat?) -> String {
            guard let value, value.isFinite, value > 0 else { return "unknown" }
            return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), Double(value))
        }
        return "per_frame_hdr=\(metadata.map(String.init) ?? "unknown")"
            + " edr=\(headroom(current)) potential_edr=\(headroom(potential))"
    }

    #if os(macOS)
    static func display(metadata: Bool?, view: NSView?) -> String {
        let screen = view?.window?.screen
        return fields(metadata: metadata, current: screen?.maximumExtendedDynamicRangeColorComponentValue,
                      potential: screen?.maximumPotentialExtendedDynamicRangeColorComponentValue)
    }
    #else
    static func display(metadata: Bool?, view: UIView?) -> String {
        let window = view?.window
        let screen = window?.windowScene?.screen
        var result = fields(metadata: metadata, current: screen?.currentEDRHeadroom, potential: screen?.potentialEDRHeadroom)
        #if compiler(>=6.2)
        if #available(iOS 26, tvOS 26, *), let view, window != nil {
            switch view.traitCollection.hdrHeadroomUsageLimit {
            case .active: result += " headroom_limit=active"
            case .inactive: result += " headroom_limit=inactive"
            case .unspecified: result += " headroom_limit=unspecified"
            @unknown default: result += " headroom_limit=unknown"
            }
        }
        #endif
        #if os(tvOS) && !targetEnvironment(simulator)
        if let window, window.responds(to: NSSelectorFromString("avDisplayManager")) {
            let manager = window.avDisplayManager
            result += " switching=\(manager.isDisplayModeSwitchInProgress) criteria_set=\(manager.preferredDisplayCriteria != nil)"
        }
        #endif
        return result
    }
    #endif
}

/// Only engine measurements cross into the readout. In particular, never pass through
/// a track title, URL, file name, device name or unrecognised decoder string.
enum PlaybackInfo {
    struct Row: Identifiable, Equatable {
        let id: String
        let value: String
        var trend: [Double?] = []
        var label: String { String(localized: String.LocalizationValue(id)) }
        var spokenValue: String {
            if value.hasSuffix(" Mb/s") {
                return value.dropLast(5) + " " + String(localized: "megabits per second")
            }
            return value
        }
    }
    struct Section: Identifiable, Equatable {
        let id: String
        let rows: [Row]
        var note: String?
        var title: String { String(localized: String.LocalizationValue(id)) }
    }

    static func sections(_ readings: [(String, String)]) -> [Section] {
        let groups = [
            ("Playback", ["Player", "Container", "Video path", "Speed"]),
            ("Video", ["Video codec", "Resolution", "Frame rate", "Input range", "Dolby Vision profile",
                       "Video decoder", "Decoded pixels", "Display buffer", "Renderer range", "Renderer request"]),
            ("Audio", ["Source audio", "Audio codec", "Audio format", "Audio pipeline", "Delivery"]),
            ("Output", ["Audio driver", "Audio output", "Output route", "Session format", "System output", "Device rate"]),
            ("Performance", ["Stream bitrate", "Video bitrate", "Audio bitrate", "Transfer rate",
                             "Buffer", "Measured FPS", "Dropped", "Decoder drops", "Stalls"]),
            ("Source details", ["Now playing", "Release", "Add-on", "Size", "Indicated bitrate"])
        ]
        return groups.compactMap { title, fields in
            let rows = fields.compactMap { field -> Row? in
                guard let value = readings.first(where: { $0.0 == field })?.1,
                      !value.isEmpty, value != "Unknown" else { return nil }
                return Row(id: field, value: value)
            }
            return rows.isEmpty ? nil : Section(id: title, rows: rows)
        }
    }

    static func videoCodec(_ raw: String?) -> String? {
        switch raw?.lowercased() {
        case "h264", "avc1", "avc3": return "H.264"
        case "hevc", "h265", "hvc1", "hev1", "dvhe", "dvh1": return "HEVC"
        case "av1", "av01": return "AV1"
        case "vp9", "vp09": return "VP9"
        case "vp8", "vp08": return "VP8"
        case "mpeg1video": return "MPEG-1"
        case "mpeg2video", "mp2v": return "MPEG-2"
        case "mpeg4", "mp4v": return "MPEG-4"
        case "vc1", "wvc1": return "VC-1"
        case "prores", "apch", "apcn", "apco", "apcs", "ap4h", "ap4x": return "ProRes"
        case "mjpeg", "jpeg": return "MJPEG"
        case "theora": return "Theora"
        default: return nil
        }
    }

    static func audioCodec(_ raw: String?) -> String? {
        guard let raw else { return nil }
        switch raw.lowercased() {
        case "lpcm", "pcm_s16le", "pcm_s24le", "pcm_s32le", "pcm_f32le": return "PCM"
        case "vorbis": return "Vorbis"
        case "dtsc", "dtsh", "dtsl", "dtse": return "DTS"
        case "mlpa": return "TrueHD"
        case "aach", "aacp", "aacl": return "AAC"
        case ".mp3": return "MP3"
        default: return PlaybackMetadataFacts.codecLabel(raw)
        }
    }

    static func container(_ raw: String?) -> String? {
        switch raw?.lowercased() {
        case "matroska,webm", "mkv": return "Matroska / WebM"
        case "matroska": return "Matroska"
        case "webm": return "WebM"
        case "mov,mp4,m4a,3gp,3g2,mj2", "mov,mp4,m4a,3gp,3g2": return "QuickTime / MP4"
        case "mov": return "QuickTime"
        case "mp4": return "MP4"
        case "mpegts", "mpegtsraw": return "MPEG-TS"
        case "mpeg": return "MPEG-PS"
        case "hls", "hls,applehttp": return "HLS"
        case "dash": return "DASH"
        case "avi", "flv", "ogg", "wav", "flac", "mp3", "aac", "asf": return raw?.uppercased()
        default: return nil
        }
    }

    static func range(_ raw: String?) -> String? {
        switch raw?.lowercased() {
        case "pq": return "HDR (PQ)"
        case "sdr": return "SDR"
        case "hlg": return "HLG"
        case "hdr10": return "HDR10"
        case "hdr10plus": return "HDR10+"
        case "dolbyvision": return "Dolby Vision"
        default: return nil
        }
    }

    static func pixels(_ raw: String?) -> String? {
        guard let value = raw?.lowercased() else { return nil }
        switch value {
        case "x420": return "P010 (x420)"
        case "420v": return "NV12 (420v)"
        case "xf20": return "P010 full range (xf20)"
        case "420f": return "NV12 full range (420f)"
        case "nv12", "p010", "p010le", "p016", "p016le", "bgra", "rgba": return value.uppercased()
        default:
            return value.range(of: #"^yuv(a|j)?(420|422|444)p((9|10|12|14|16)(le|be)?)?$"#,
                               options: .regularExpression) == nil ? nil : value
        }
    }

    static func resolution(_ w: Int, _ h: Int) -> String? {
        guard (1...65536).contains(w), (1...65536).contains(h) else { return nil }
        return "\(w)×\(h)"
    }

    static func fps(_ value: Double?) -> String? {
        guard let value, value > 0, value <= 1000 else { return nil }
        return String(format: "%.3f fps", value)
    }

    static func bitrate(_ value: Double?) -> String? {
        guard let value, value > 0, value <= 1e12 else { return nil }
        return value >= 1e6 ? String(format: "%.2f Mbps", value / 1e6) : String(format: "%.0f kbps", value / 1000)
    }

    static func buffer(_ seconds: Double?) -> String? {
        guard let seconds, (0...604800).contains(seconds) else { return nil }
        return String(format: String(localized: "%.1f s ahead"), seconds)
    }

    static func audioFormat(channels: Int?, layout: String? = nil, rate: Double?) -> String? {
        var parts: [String] = []
        if let channels, (1...64).contains(channels) { parts.append("\(channels)ch") }
        if let layout, let count = ["mono": 1, "stereo": 2, "2.1": 3, "3.0": 3, "quad": 4, "4.0": 4,
                                    "5.0": 5, "5.0(side)": 5, "5.1": 6, "5.1(side)": 6, "6.1": 7,
                                    "7.1": 8, "7.1(wide)": 8, "5.1.2": 8, "5.1.4": 10, "7.1.2": 10,
                                    "7.1.4": 12, "9.1.6": 16][layout], channels == nil || count == channels {
            parts.append(layout)
        }
        if let rate, (1000...1536000).contains(rate) {
            parts.append(String(format: "%g kHz", rate / 1000))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Whitelist tokens from the runtime's decoder descriptions. Any new free-form
    /// label stays hidden until its format is understood.
    static func decoder(_ value: String?) -> String? {
        guard let value, (1...80).contains(value.utf8.count),
              value.range(of: #"^[a-zA-Z0-9: .→()+_-]+$"#, options: .regularExpression) != nil else { return nil }
        let known: Set = ["videotoolbox", "dav1d", "libavcodec", "hw", "sw", "avplayer", "coreaudio",
                          "stream-copy", "bridge", "atmos", "joc", "dts:x", "apac", "pcm", "renderer", "compressed",
                          "system", "decoder", "binaural", "5.1.2", "5.1.4", "7.1.2", "7.1.4", "9.1.6"]
        let tokens = value.lowercased().split { " →()+".contains($0) }.map(String.init)
        guard !tokens.isEmpty, tokens.allSatisfy({ known.contains($0) || videoCodec($0) != nil || audioCodec($0) != nil })
        else { return nil }
        return value
    }
}

/// Numeric evidence from the mounted transport. This boundary deliberately has no
/// URL, source name, device identifier, advertised bitrate or nominal frame rate.
struct PlaybackMeterInput {
    enum Path { case demux, direct, remux, sampleBuffer, hls, hlsRemux }
    var path: Path
    var revision: UInt64
    var running: Bool
    var ahead: Double?
    var cached: ClosedRange<Double>?
    var bytes: Int64?
    var inputBytesPerSecond: Int?
    var dropped: Int?
    var outputCount: UInt64?
    var sourceBytes: Int64?
    var sourceEpoch: UInt64?
    var totalFrameDelay: Double?
    var activeTransferMbps: Double?

    static func bounds(at time: Double, ranges: [(Double, Double)]) -> ClosedRange<Double>? {
        guard time.isFinite else { return nil }
        var span: ClosedRange<Double>?
        for (start, end) in ranges.filter({ $0.0.isFinite && $0.1.isFinite && $0.1 > $0.0 })
            .sorted(by: { $0.0 < $1.0 }) {
            if let previous = span, start <= previous.upperBound {
                span = previous.lowerBound...max(previous.upperBound, end)
            } else if start > time {
                break
            } else {
                span = start...end
            }
        }
        return span?.contains(time) == true ? span : nil
    }

    static func totalBytes(_ counts: [Int64]) -> Int64? {
        guard !counts.isEmpty else { return nil }
        var total: Int64 = 0
        for count in counts {
            guard count >= 0, count <= Int64.max - total else { return nil }
            total += count
        }
        return total
    }
}
