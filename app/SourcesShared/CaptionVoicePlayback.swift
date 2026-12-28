import Foundation

struct CaptionVoiceChoice: Identifiable, Equatable {
    let id: String
    let name: String
    let language: String

    func compatible(with tag: String) -> Bool {
        guard id.hasPrefix("com.apple.voice.") || id.hasPrefix("com.apple.speech.synthesis.voice."),
              !name.isEmpty, let actual = TrackLanguage(language) else { return false }
        guard let target = TrackLanguage(tag) else { return ["", "und", "unknown", "unk"].contains(tag.lowercased()) }
        return actual.rank(for: target) != nil
    }
}

/// Only an admitted, settled player sample can start speech. The deadline can
/// stop an utterance during a stall, but can never advance to the next line.
@MainActor final class CaptionVoicePlayback {
    private let cues: [SubtitleTimedCue]
    /// Maximum end through each cue. The first prefix reaching the clock identifies the first active line.
    private let latestEnds: [Int64]
    private let speak: (String, Double, Double) -> Bool
    private let stop: () -> Void
    private var deadline: Task<Void, Never>?
    private var last: Int?
    private var lastRate = 0.0
    private var lastVolume = 0.0
    private var lastOffset: Int64 = 0
    private var retired = false

    init?(cues: [SubtitleTimedCue], speak: @escaping (String, Double, Double) -> Bool, stop: @escaping () -> Void) {
        guard !cues.isEmpty, cues.count <= 12_000 else { return nil }
        var ends = [Int64]()
        ends.reserveCapacity(cues.count)
        var previous: Int64 = 0
        for cue in cues {
            guard cue.startMs >= previous, cue.endMs > cue.startMs, cue.endMs <= 604_800_000 else { return nil }
            previous = cue.startMs
            ends.append(max(ends.last ?? 0, cue.endMs))
        }
        latestEnds = ends
        self.cues = cues
        self.speak = speak
        self.stop = stop
    }

    static func music(_ text: String) -> Bool {
        text.range(of: #"[♩♪♫♬🎵🎶]|\b(?:lyrics?|karaoke|singing|sings|song|music)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    func sample(positionMs: Int64, offsetMs: Int64, rate: Double, volume: Double,
                visible: (String) -> Bool) -> Bool {
        guard !retired else { return false }
        guard (0...604_800_000).contains(positionMs), offsetMs.magnitude <= 120_000,
              rate > 0, rate <= 4, volume > 0, volume <= 1 else { interrupt(); return true }
        let time = positionMs - offsetMs
        var low = 0, high = cues.count
        while low < high {
            let mid = (low + high) / 2
            if latestEnds[mid] < time { low = mid + 1 } else { high = mid }
        }
        // SubtitleCueRenderer subtracts the offset in seconds and includes the earlier line's end.
        // At a shared endpoint that line has no time left, so wait for the next sample.
        let clock = Double(positionMs) / 1000 - Double(offsetMs) / 1000
        guard low < cues.count, Double(cues[low].startMs) / 1000 <= clock, time < cues[low].endMs else {
            interrupt(); last = nil; return true
        }
        let index = low, cue = cues[index]
        if last == index {
            if deadline != nil, lastRate != rate || lastOffset != offsetMs || lastVolume != volume || !visible(cue.text) {
                interrupt()
            }
            return true
        }
        interrupt()
        last = index
        guard cue.text.utf16.count <= 512, cue.text.rangeOfCharacter(from: .alphanumerics) != nil,
              !Self.music(cue.text), visible(cue.text) else { return true }
        guard speak(cue.text, rate, volume) else { retire(); return false }
        lastRate = rate
        lastVolume = volume
        lastOffset = offsetMs
        let remaining = Double(cue.endMs - time) / rate
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(remaining)) } catch { return }
            self?.interrupt()
        }
        return true
    }

    func interrupt() {
        guard let deadline else { return }
        deadline.cancel()
        self.deadline = nil
        stop()
    }

    func retire() {
        retired = true
        interrupt()
    }
}
