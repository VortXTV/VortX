import Foundation

@main
enum SubtitleCuePreviewTests {
    private static func check(_ pass: Bool, _ name: String) {
        guard pass else { print("FAIL \(name)"); exit(1) }
        print("PASS \(name)")
    }

    private static let sample = """
    1
    00:00:01,100 --> 00:00:02,200
    Héllo
    שלום

    2
    00:00:06,300 --> 00:00:08,500
    Second

    3
    00:00:08,400 --> 00:00:08,999
    Overlap

    """

    private static func pcm(rate: UInt32 = 8000, silence: Bool = false) -> Data {
        var bytes = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
        }
        let length: UInt32 = 8000 * 12 * 4
        bytes.append(contentsOf: "RIFF".utf8)
        append(length + 36)
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(2))
        append(rate)
        append(rate * 4)
        append(UInt16(4))
        append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(length)
        bytes.append(Data(count: Int(length)))
        if !silence {
            bytes[44 + 4 * 8000 * 3 + 1] = 128
            bytes[44 + 4 * 8000 * 7 + 3] = 64
        }
        return bytes
    }

    static func main() async throws {
        var track = MPVTrack(id: 5, type: "sub", title: "English /home/private", lang: "und", selected: true,
                             forced: true, hearingImpaired: true, subtitleCodec: "hdmv_pgs_subtitle")
        let bitmap = SubtitleTrackInspection.primary([track], secondary: -1, aligned: false)
        check(bitmap?.format == .bitmap("PGS") && bitmap?.language == nil && bitmap?.forced == true &&
              bitmap?.sdh == true && bitmap?.label.contains("private") == false, "only stated metadata, no title inference")
        track = MPVTrack(id: 5, type: "sub", title: "", lang: "pt-BR", selected: true, subtitleCodec: "subrip")
        check(SubtitleTrackInspection.primary([track], secondary: -1, aligned: false)?.language == "pt-br" &&
              SubtitleTrackInspection.format("subrip") == .text("SRT"), "regional language and text format")
        check(SubtitleTrackInspection.format("unexpected/secret") == .unknown &&
              SubtitleTrackInspection.format("xsub") == .bitmap("XSUB"), "closed codec labels")
        check(SubtitleTrackInspection.primary([track, track], secondary: -1, aligned: false) == nil &&
              SubtitleTrackInspection.primary([track], secondary: 5, aligned: false) == nil &&
              SubtitleTrackInspection.primary([track], secondary: -1, aligned: true) == nil, "ambiguous, secondary and aligned rows excluded")
        track.unavailableReason = "blocked"
        check(SubtitleTrackInspection.primary([track], secondary: -1, aligned: false) == nil, "blocked tracks excluded")
        track.unavailableReason = nil
        track.isAddedSubtitle = true
        check(SubtitleTrackInspection.primary([track], secondary: -1, aligned: false) == nil, "added files are not embedded")

        check(SubtitleTrackInspection.codec([0x77767474]) == "wvtt" && SubtitleTrackInspection.codec([]) == nil &&
              SubtitleTrackInspection.codec([0x77767474, 0x74783367]) == nil, "only unambiguous four-character codes")
        let path = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try await Task.detached {
            let data = Data(("\u{FEFF}" + sample.replacingOccurrences(of: "\n", with: "\r\n")).utf8)
            let input = path.appendingPathComponent("test.srt")
            let wav = path.appendingPathComponent("test.wav")
            try data.write(to: input)
            defer { try? FileManager.default.removeItem(at: input); try? FileManager.default.removeItem(at: wav) }
            var draft = try SubtitleCuePreview.picked(input, at: 6200, permits: { true })
            check(draft.cues.count == 3 && draft.index == 1 && draft.cues[0].text == "Héllo\nשלום", "UTF-8 BOM, CRLF, multiline and closest cue")
            let vtt = path.appendingPathComponent("sample.vtt")
            defer { try? FileManager.default.removeItem(at: vtt) }
            try Data("WEBVTT\n\n00:06.300 --> 00:08.500\nSecond\n\n".utf8).write(to: vtt)
            let converted = try SubtitleCuePreview.picked(vtt, at: 0, permits: { true })
            check(converted.selected == draft.cues[1], "plain WebVTT converts without timing drift")
            let original = try draft.export(permits: { true })
            check(String(decoding: original, as: UTF8.self) == sample + "\n", "plain UTF-8 SRT round trip with overlap")
            draft.nudge(-1)
            draft.nudge(1)
            draft.nudge(1)
            check(draft.tenths == 1 && draft.selected.startMs == 6400, "right and left shift every cue on the 100 ms grid")
            let moved = try draft.export(permits: { true })
            check(String(decoding: moved, as: UTF8.self).contains("00:00:01,200 --> 00:00:02,300"), "export uses displayed total")
            draft.undo()
            check(draft.tenths == 0 && draft.selected.startMs == 6300, "undo restores previous offset")
            draft.move(1)
            draft.move(1)
            check(draft.index == 2, "next stops at last cue")
            draft.seek(to: 0)
            check(draft.index == 0, "direct cue navigation")
            draft.seek(to: 1)
            check(SubtitleLineComparison.time(-1234) == "−00:00:01.234", "early TV offsets stay visible")
            for _ in 0..<20 { draft.nudge(-1) }
            check(draft.tenths == -11, "no negative timestamps or clipped lines")
            for _ in 0..<1300 { draft.nudge(1) }
            check(draft.tenths == 1200, "offset limit")
            let window = draft.window
            check(window.contains(draft.selected.startMs) && window.count == 10000, "timeline follows large offsets")
            let narrow = draft.markers(width: 240)
            let wide = draft.markers(width: 640)
            check(narrow.count == wide.count && narrow.count > 0 && zip(narrow, wide).allSatisfy {
                abs($0.left / 240 - $1.left / 640) < 0.00001 && $0.right > $0.left &&
                $1.right <= 640 && $0.left >= 0
            } && draft.markers(width: .nan).isEmpty, "portrait and landscape retain relative positions")
            check((try? draft.export(permits: { false })) == nil, "revoked export")
            let transfer = try SubtitleCuePreview.mounted(data, at: 0, tenths: 2, permits: { true })
            check(transfer.tenths == 2 && (try? transfer.export(permits: { true })) == nil, "TV transfer cannot export")
            var early = try SubtitleCuePreview.mounted(data, at: 0, tenths: -40, permits: { true })
            early.seek(to: 0)
            check(early.window.contains(early.selected.startMs) && early.markers(width: 300).contains { $0.index == early.index },
                  "a negative player delay keeps the selected marker on the ruler")
            let bad: [Data] = [
                Data([0xff, 0x00]), data + Data([0xff]), data + Data([0]), data + Data("\nbad\n".utf8),
                Data(sample.replacingOccurrences(of: "02,200", with: "00,200").utf8),
                Data(sample.replacingOccurrences(of: ":06,300", with: ":66,300").utf8),
                Data(sample.replacingOccurrences(of: "Second", with: "<script>alert</script>").utf8),
                Data(sample.replacingOccurrences(of: "\n\n2", with: "\n2").utf8),
                Data(repeating: 32, count: SubtitleTimingContract.VIEWER_FILE_MAX_BYTES + 1),
                Data(String(repeating: "1\n00:00:00,000 --> 00:00:01,000\nx\n\n", count: 12001).utf8),
            ]
            for (i, invalid) in bad.enumerated() {
                check((try? SubtitleCuePreview.mounted(invalid, at: 0, tenths: 0, permits: { true })) == nil,
                      "malformed, oversized and truncated outputs refused wholesale \(i)")
            }
            check((try? SubtitleCuePreview.picked(URL(string: "https://example.invalid/test.srt")!, at: 0, permits: { true })) == nil &&
                  (try? SubtitleCuePreview.picked(input, at: 0, permits: { false })) == nil, "remote input and revoked read refused")
            let symlink = path.appendingPathComponent("linked.srt")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: input)
            defer { try? FileManager.default.removeItem(at: symlink) }
            check((try? SubtitleCuePreview.picked(symlink, at: 0, permits: { true })) == nil, "links cannot supply subtitle data")
            try pcm().write(to: wav)
            let peaks = try SubtitleCueWaveform.read(wav, window: 2000..<12000, permits: { true })
            check(peaks.count == 100 && peaks[10] == 1 && peaks[50] == 0.5 && peaks.filter { $0 > 0 }.count == 2,
                  "bounded PCM window preserves impulse position, polarity and both channels")
            check((try? SubtitleCueWaveform.read(wav, window: 0..<60000, permits: { true })) == nil &&
                  (try? SubtitleCueWaveform.read(wav, window: 0..<10000, permits: { false })) == nil,
                  "out-of-budget audio and revoked read refused")
            for badWave in [pcm(silence: true), pcm(rate: 0), Data(pcm().prefix(80)), data] {
                try badWave.write(to: wav)
                check((try? SubtitleCueWaveform.read(wav, window: 0..<10000, permits: { true })) == nil, "no invented signal")
            }
            withUnsafeCurrentTask { $0?.cancel() }
            check((try? SubtitleCuePreview.picked(input, at: 0, permits: { true })) == nil &&
                  (try? draft.export(permits: { true })) == nil, "task cancellation blocks reads and writes")
        }.value
    }
}
