import Foundation

/// Inspect only the published selection. Never open a track, parse a title or display arbitrary codec strings.
struct SubtitleTrackInspection {
    enum Format: Equatable {
        case text(String), bitmap(String), unknown
    }

    let id: Int
    let language: String?
    let format: Format
    let forced: Bool
    let sdh: Bool

    static func primary(_ tracks: [MPVTrack], secondary: Int, aligned: Bool) -> Self? {
        let primary = tracks.filter { $0.type == "sub" && $0.selected && $0.id != secondary }
        guard !aligned, primary.count == 1, let track = primary.first, track.id >= 0, track.isSelectable,
              !track.isAddedSubtitle, tracks.filter({ $0.id == track.id }).count == 1 else { return nil }
        return Self(id: track.id, language: TrackLanguage(track.lang)?.code, format: format(track.subtitleCodec),
                    forced: track.forced, sdh: track.hearingImpaired)
    }

    static func codec(_ values: [NSNumber]) -> String? {
        guard values.count == 1, let value = values.first else { return nil }
        return withUnsafeBytes(of: value.uint32Value.bigEndian) { String(bytes: $0, encoding: .ascii) }
    }

    static func format(_ codec: String?) -> Format {
        guard let codec, codec.utf8.count < 40 else { return .unknown }
        switch codec.lowercased() {
        case "srt", "subrip", "s_text/utf8": return .text("SRT")
        case "ass", "s_text/ass": return .text("ASS")
        case "ssa", "s_text/ssa": return .text("SSA")
        case "vtt", "webvtt", "wvtt", "s_text/webvtt": return .text("WebVTT")
        case "mov_text", "tx3g": return .text("TX3G")
        case "ttml", "stpp": return .text("TTML")
        case "eia_608", "c608": return .text("CEA-608")
        case "c708": return .text("CEA-708")
        case "pgs", "hdmv_pgs_subtitle", "s_hdmv/pgs": return .bitmap("PGS")
        case "dvd_subtitle", "dvdsub", "vobsub", "s_vobsub": return .bitmap("VobSub")
        case "dvb_subtitle", "dvbsub": return .bitmap("DVB")
        case "xsub": return .bitmap("XSUB")
        default: return .unknown
        }
    }

    var label: String {
        var fields = [String(localized: "Embedded subtitle") + " #\(id)",
                      language?.uppercased() ?? String(localized: "Language unknown")]
        switch format {
        case .text(let codec): fields.append(String(localized: "Text") + " · " + codec)
        case .bitmap(let codec): fields.append(String(localized: "Bitmap") + " · " + codec)
        case .unknown: fields.append(String(localized: "Format unknown"))
        }
        if forced { fields.append(String(localized: "Forced")) }
        if sdh { fields.append("SDH") }
        return fields.joined(separator: " · ")
    }

    func capabilities(adjustable: Bool) -> String {
        adjustable ? String(localized: "Timing available · Embedded export unavailable")
            : String(localized: "Playback only · Embedded export unavailable")
    }
}

/// The picker supplies the only file URLs. Reject non-local volumes, links, cloud placeholders and special files
/// before opening a handle. A security scope exists only for one bounded operation.
private enum CueLocalFile {
    static func read<T>(_ url: URL, permits: () -> Bool, body: (FileHandle, Int) throws -> T) throws -> T {
        guard !Task.isCancelled, permits(), url.isFileURL, url.host?.isEmpty != false,
              url.query == nil, url.fragment == nil else { throw CocoaError(.fileReadNoPermission) }
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        let facts = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .volumeIsLocalKey,
                                                    .ubiquitousItemDownloadingStatusKey, .fileSizeKey])
        guard facts.isRegularFile == true, facts.isSymbolicLink == false, facts.volumeIsLocal == true,
              facts.ubiquitousItemDownloadingStatus != .notDownloaded, let count = facts.fileSize, count > 0,
              permits(), !Task.isCancelled else { throw CocoaError(.fileReadNoPermission) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let result = try body(handle, count)
        guard permits(), !Task.isCancelled else { throw CancellationError() }
        return result
    }
}

/// An isolated draft. No player file, downloaded sidecar, URL or provider response can be handed to the exporter.
/// The strict plain-text subset rejects a whole file instead of silently losing styles, malformed or excess cues.
struct SubtitleCuePreview: Sendable {
    private typealias Limits = SubtitleTimingContract
    let exportable: Bool
    let cues: [SubtitleTimedCue]
    private let latestEnd: Int64
    private(set) var index: Int
    private(set) var tenths: Int64
    private var history: [Int64] = []
    var canUndo: Bool { !history.isEmpty }

    static func picked(_ url: URL, at position: Int64, permits: () -> Bool) throws -> Self {
        let ext = url.pathExtension.lowercased()
        guard ext == "srt" || ext == "vtt" else { throw CocoaError(.fileReadUnknown) }
        return try CueLocalFile.read(url, permits: permits) { handle, size in
            guard size <= Limits.VIEWER_FILE_MAX_BYTES,
                  let data = try handle.read(upToCount: size + 1), data.count == size else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try Self(data, vtt: ext == "vtt", exportable: true, at: position, tenths: 0, permits: permits)
        }
    }

    static func mounted(_ data: Data, at position: Int64, tenths: Int64, permits: () -> Bool) throws -> Self {
        try Self(data, vtt: false, exportable: false, at: position, tenths: tenths, permits: permits)
    }

    private init(_ data: Data, vtt: Bool, exportable: Bool, at position: Int64, tenths: Int64,
                 permits: () -> Bool) throws {
        let invalid = CocoaError(.fileReadCorruptFile)
        guard permits(), !Task.isCancelled, data.count <= Limits.VIEWER_FILE_MAX_BYTES,
              let utf8 = String(data: data, encoding: .utf8), !data.contains(0) else { throw invalid }
        let text = utf8.replacingOccurrences(of: "\r\n", with: "\n")
        let content = text.first == "\u{feff}" ? text.dropFirst() : text[...]
        var lines = content.split(separator: "\n", maxSplits: 100_000, omittingEmptySubsequences: false)[...]
        guard lines.count <= 100_000 else { throw invalid }
        if vtt {
            guard lines.first == "WEBVTT", lines.dropFirst().first == "" else { throw invalid }
            lines = lines.dropFirst(2)
        }
        var parsed: [SubtitleTimedCue] = []
        var end: Int64 = 0
        while let first = lines.first {
            guard !Task.isCancelled else { throw CancellationError() }
            if parsed.count.isMultiple(of: 128), !first.isEmpty, !permits() { throw CancellationError() }
            if first.isEmpty { lines = lines.dropFirst(); continue }
            guard parsed.count < Limits.LINE_LIST_MAX_CUES, first.utf8.count <= 80 else { throw invalid }
            if !first.contains("-->") {
                guard first.utf8.count <= 10, first.utf8.allSatisfy({ (48...57).contains($0) }) else { throw invalid }
                lines = lines.dropFirst()
            }
            guard let timing = lines.first, timing.utf8.count <= 40,
                  let times = Self.times(timing, vtt: vtt), times.start < times.end,
                  times.start >= (parsed.last?.startMs ?? 0) else { throw invalid }
            lines = lines.dropFirst()
            let body = lines.prefix { !$0.isEmpty }
            guard !body.isEmpty, body.count <= 32 else { throw invalid }
            let caption = body.joined(separator: "\n")
            guard caption.utf8.count <= 16_384, !caption.contains("<"), !caption.contains("-->"),
                  !caption.contains("{\\"), !caption.contains("\u{fffd}"),
                  body.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  caption.unicodeScalars.allSatisfy({ $0 == "\n" || !CharacterSet.controlCharacters.contains($0) })
            else { throw invalid }
            parsed.append(SubtitleTimedCue(startMs: times.start, endMs: times.end, text: caption))
            end = max(end, times.end)
            lines = lines.dropFirst(body.count)
        }
        guard !parsed.isEmpty, permits(), !Task.isCancelled, position >= 0, position <= Limits.CUE_TIMELINE_MAX_MS,
              tenths.magnitude <= UInt64(Limits.HAND_MAX_ABS_S * 10) else { throw invalid }
        self.exportable = exportable
        self.cues = parsed
        self.latestEnd = end
        self.tenths = tenths
        let target = position - tenths * 100
        self.index = parsed.indices.min { abs(parsed[$0].startMs - target) < abs(parsed[$1].startMs - target) } ?? 0
    }

    private static func times(_ line: Substring, vtt: Bool) -> (start: Int64, end: Int64)? {
        if !vtt { return SubtitleLineIndex.timing(line) }
        guard !line.contains(",") else { return nil }
        let parts = line.components(separatedBy: " --> ")
        guard parts.count == 2 else { return nil }
        let srt = parts.map { ($0.utf8.count == 9 ? "00:" : "") + $0.replacingOccurrences(of: ".", with: ",") }
        return SubtitleLineIndex.timing(srt.joined(separator: " --> ")[...])
    }

    private func shifted(_ cue: SubtitleTimedCue) -> SubtitleTimedCue {
        .init(startMs: cue.startMs + tenths * 100, endMs: cue.endMs + tenths * 100, text: cue.text)
    }

    var selected: SubtitleTimedCue { shifted(cues[index]) }

    mutating func seek(to value: Int) {
        index = min(cues.count - 1, max(0, value))
    }

    mutating func move(_ direction: Int) {
        seek(to: index + direction.signum())
    }

    func canNudge(_ direction: Int) -> Bool {
        let next = tenths + Int64(direction.signum())
        return direction != 0 && abs(next) <= Int64(Limits.HAND_MAX_ABS_S * 10)
            && (!exportable || (cues[0].startMs + next * 100 >= 0 && latestEnd + next * 100 <= Limits.CUE_TIMELINE_MAX_MS))
    }

    mutating func nudge(_ direction: Int) {
        guard canNudge(direction) else { return }
        if history.count == 128 { history.removeFirst() }
        history.append(tenths)
        tenths += Int64(direction.signum())
    }

    mutating func undo() {
        if let last = history.popLast() { tenths = last }
    }

    func export(permits: () -> Bool) throws -> Data {
        guard exportable, permits(), !Task.isCancelled else { throw CancellationError() }
        var output: [SubtitleTimedCue] = []
        for cue in cues {
            guard !Task.isCancelled else { throw CancellationError() }
            output.append(shifted(cue))
        }
        guard let data = SubtitleTimingMath.srt(output), data.count <= Limits.VIEWER_FILE_MAX_BYTES,
              permits(), !Task.isCancelled else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    /// Keep the ruler still for small nudges. Recenter in whole four-second steps for a larger correction.
    var window: Range<Int64> {
        let center = cues[index].startMs + tenths / 40 * 4000
        let start = selected.startMs
        let inFile = (0..<Limits.CUE_TIMELINE_MAX_MS).contains(start)
        let left = inFile ? min(Limits.CUE_TIMELINE_MAX_MS - 10_000, max(0, center - 5000)) : center - 5000
        return left..<(left + 10_000)
    }

    struct Marker {
        let index: Int
        let left: Double
        let right: Double
    }

    func markers(width: Double) -> [Marker] {
        guard width.isFinite, width > 0 else { return [] }
        let range = window
        let visible = max(index - 12, 0)...min(index + 12, cues.count - 1)
        return visible.compactMap { i in
            let cue = shifted(cues[i])
            let start = max(range.lowerBound, cue.startMs), end = min(range.upperBound, cue.endMs)
            guard end > start else { return nil }
            return Marker(index: i, left: Double(start - range.lowerBound) / 10_000 * width,
                          right: Double(end - range.lowerBound) / 10_000 * width)
        }
    }
}

/// Read at most 64 KiB of WAV headers and ten seconds of uncompressed 16-bit PCM. No decoder, playback
/// URL or audio session participates. Peaks occupy absolute 100 ms bins, including silence after EOF.
enum SubtitleCueWaveform {
    static func read(_ url: URL, window: Range<Int64>, permits: () -> Bool) throws -> [Double] {
        let invalid = CocoaError(.fileReadCorruptFile)
        guard url.pathExtension.lowercased() == "wav", window.lowerBound >= 0,
              window.upperBound <= SubtitleTimingContract.CUE_TIMELINE_MAX_MS, window.count == 10_000 else { throw invalid }
        return try CueLocalFile.read(url, permits: permits) { handle, size in
            guard let bytes = try handle.read(upToCount: 65_536), bytes.count >= 44,
                  bytes.starts(with: "RIFF".utf8), bytes[8..<12].elementsEqual("WAVE".utf8) else { throw invalid }
            func word(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
            func length(_ i: Int) -> Int { word(i) | word(i + 2) << 16 }
            guard length(4) + 8 == size else { throw invalid }
            var offset = 12, channels = 0, rate = 0
            while offset + 8 <= bytes.count {
                let kind = bytes[offset..<(offset + 4)]
                let count = length(offset + 4)
                offset += 8
                guard offset + count <= size else { throw invalid }
                if kind.elementsEqual("fmt ".utf8) {
                    guard channels == 0, count >= 16, offset + 16 <= bytes.count,
                          word(offset) == 1, word(offset + 14) == 16 else { throw invalid }
                    channels = word(offset + 2)
                    rate = length(offset + 4)
                    guard (1...2).contains(channels), (8000...96000).contains(rate),
                          word(offset + 12) == channels * 2, length(offset + 8) == rate * channels * 2 else { throw invalid }
                } else if kind.elementsEqual("data".utf8) {
                    let stride = channels * 2
                    guard stride > 0, count % stride == 0, permits(), !Task.isCancelled else { throw invalid }
                    let first = Int(window.lowerBound) * rate / 1000
                    let frames = min(10 * rate, count / stride - first)
                    guard frames > 0 else { throw invalid }
                    try handle.seek(toOffset: UInt64(offset + first * stride))
                    guard let pcm = try handle.read(upToCount: frames * stride),
                          pcm.count == frames * stride else { throw invalid }
                    var peaks = [Double](repeating: 0, count: 100)
                    try pcm.withUnsafeBytes { buffer in
                        for frame in 0..<frames {
                            if frame.isMultiple(of: 4096), Task.isCancelled || !permits() { throw CancellationError() }
                            let bin = frame * 10 / rate
                            for channel in 0..<channels {
                                let sample = buffer.loadUnaligned(fromByteOffset: frame * stride + channel * 2, as: Int16.self)
                                peaks[bin] = max(peaks[bin], Double(Int16(littleEndian: sample).magnitude) / 32768)
                            }
                        }
                    }
                    guard peaks.contains(where: { $0 > 0 }) else { throw invalid }
                    return peaks
                }
                offset += count + count % 2
            }
            throw invalid
        }
    }
}
